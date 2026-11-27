import Foundation
import os
import RChat
import RHome

/// One per turn. Every tool call goes through `run`: it is traced, classified, approved when it
/// changes something, audited, and counted. Failures come back as results that say they failed, so the model can
/// recover; only cancellation propagates.
public final class ToolGate: Sendable {
    /// The limit when no turn is running, as for a single call from `rick tools call`. Inside a turn the limit is the turn budget's.
    package static let callLimit = TurnBudget.standard.toolCalls
    package let approver: Approver
    package let trace: ToolTrace
    package let results: ResultBudget
    /// Refuses every call that would ask the user to allow more than a read, because those are exactly the calls that change something.
    package let readOnly: Bool
    /// Holds what a change replaced. Without one nothing counts as reversible, so every write asks.
    package let undo: UndoJournal?
    package let taskID: TaskID?
    package let caller: String
    /// Set for a call that comes from a script or another program, not the person's chat: its reads of data Rick's grants hold ask first.
    package let askReads: Bool
    static let grantHeld: Set<String> = ["app", "calendar", "reminders", "contacts", "mail", "messages", "meeting_search", "chat_search", "brief", "personal"]
    private let calls = OSAllocatedUnfairLock(initialState: 0)

    public init(approver: Approver, trace: ToolTrace, results: ResultBudget = .fallback, readOnly: Bool = false, undo: UndoJournal? = nil, taskID: TaskID? = nil, caller: String = "chat", askReads: Bool = false) {
        self.approver = approver; self.trace = trace; self.results = results; self.readOnly = readOnly
        self.undo = undo; self.taskID = taskID; self.caller = caller; self.askReads = askReads
    }

    /// One page of text: the usual page, or less in a small context, leaving room for the paging hint.
    package var window: Int { window(after: "") }

    /// `window` less a heading such as the file path, which the model also pays for.
    package func window(after heading: String) -> Int { max(min(Page.characters, results.characters - 200) - heading.count, 200) }

    /// Sentinel's check before this call sends a request to `destination` (an address or a host). Throws when the domain is blocked or the person refuses it.
    package func sentinel(_ destination: String, via tool: String) async throws { try await approver.guardOutbound(destination, via: tool, taskID: taskID, caller: caller) }

    /// Sentinel's check for a request already under way (a redirect, a page navigating on its own), which cannot ask. Nil when it may go on, else why it was stopped.
    package func sentinelRefusal(_ destination: String) async -> String? { await approver.refusal(forNewHost: destination, taskID: taskID, caller: caller) }

    /// Whether a call would run now without a card, so it may start beside other calls: `ask` has nothing to ask, or only a read the approver lets through,
    /// and Sentinel has no question about `destination`. Pass the same `ask` and `scope` as `run`. No effect: nothing is shown, logged or saved.
    /// The answer holds while only such calls run, since none of them changes the settings it reads.
    package func runsUnasked(_ tool: String, _ action: String, destination: String? = nil, scope: () -> String? = { nil }, ask: () async throws -> Ask?) async -> Bool {
        if let destination, !(await approver.passesSentinel(destination, taskID: taskID, caller: caller)) { return false }
        var asked: Ask?
        do { asked = try await ask() } catch { return false }
        if asked == nil, askReads, Self.grantHeld.contains(tool) { asked = Ask("", .read) }
        guard let asked else { return true }
        guard asked.risk == .read else { return false }
        return await approver.allowsWithoutCard(ApprovalRequest(tool: tool, action: action, summary: asked.card, risk: .read, scope: scope(), askEveryTime: asked.askEveryTime, alwaysAsk: asked.alwaysAsk != nil, taskID: taskID, caller: caller))
    }

    /// What the user is shown and how risky the call is. `workspace` marks a change inside the user's workspace; it skips the prompt only when the journal can undo it.
    public struct Ask {
        package var summary: String
        package var risk: Risk
        /// What the card labels the risk as, when the call's own classifier finds it safer than `risk` asks for.
        package var shownRisk: Risk?
        package var workspace: Bool
        /// No "always allow" and no auto mode: every call is asked about.
        package var askEveryTime: Bool
        /// Why this call asks even on Auto and under the session pass (a payment, a bulk delete outside the workspace), in the words the card opens with. Implies `askEveryTime`.
        package var alwaysAsk: String?
        /// Where the call sends a request. Sentinel checks each once the read-only refusal has passed, so a refused change never raises a card.
        package var destinations: [String]
        public init(_ summary: String, _ risk: Risk, workspace: Bool = false, askEveryTime: Bool = false, destinations: [String] = [], shownRisk: Risk? = nil, alwaysAsk: String? = nil) {
            self.alwaysAsk = alwaysAsk; self.summary = summary; self.risk = risk; self.shownRisk = shownRisk; self.workspace = workspace; self.askEveryTime = askEveryTime; self.destinations = destinations
        }
        /// The reason a call always asks, then what it does.
        package var card: String { alwaysAsk.map { $0 + "\n\n" + summary } ?? summary }
    }

    /// Audits a change that another gate has already approved, so it gets no second prompt: the decision is logged before `body` runs and its result after.
    public func audited(_ tool: String, _ action: String, _ ask: Ask, _ body: () async throws -> String) async throws -> String {
        let authorization = try await approver.note(ApprovalRequest(tool: tool, action: action, summary: ask.summary, risk: ask.risk, taskID: taskID, caller: caller))
        do {
            let result = try await body()
            await approver.finish(authorization, error: nil, undo: ask.risk.isHighStakes ? "none" : nil)
            return result
        } catch {
            await approver.finish(authorization, error: error.localizedDescription, undo: nil)
            throw error
        }
    }

    /// What the call in progress leaves beside its result: the undo entry it wrote and the card it attached.
    private final class Note: Sendable {
        private let id = OSAllocatedUnfairLock<String?>(initialState: nil)
        private let attached = OSAllocatedUnfairLock<(tree: WidgetTree, fallback: String)?>(initialState: nil)
        var value: String? { get { id.withLock { $0 } } set { id.withLock { $0 = newValue } } }
        var card: (tree: WidgetTree, fallback: String)? { get { attached.withLock { $0 } } set { attached.withLock { $0 = newValue } } }
    }
    @TaskLocal private static var note: Note?

    /// True while a card's tap runs its call. A tool may read it to treat the call as the person's own action, such as skipping a card for a change they can undo; a call that always asks keeps asking.
    @TaskLocal public static var tapped = false

    /// Shows `tree` in the chat as a card beside this call's result, with no model call, as the `card` tool's own cards are. Call it from inside a tool's `run` body; a later call replaces an earlier one, and a call that fails shows nothing.
    /// `fallback` is what a voice, the command line and any surface that cannot draw the card say instead; it defaults to the card's own words. Build a change-and-undo card with `WidgetTree.notice`.
    public func attach(_ tree: WidgetTree, fallback: String = "") {
        Self.note?.card = (tree, WidgetCard.fallback(fallback, for: tree))
    }

    /// Tells the person, beside the tool steps, what the running call is waiting for.
    public func notify(_ text: String) { trace.report(child: .notice(text: text)) }

    /// Keeps what is needed to reverse the change about to happen. Throws when it cannot, so the change does not happen.
    package func journal(_ tool: String, _ summary: String, _ recipe: UndoEntry.Recipe, backup: URL? = nil) async throws {
        guard let undo else { return }
        Self.note?.value = try await undo.record(tool: tool, summary: summary, recipe, backup: backup).id
    }

    /// The id of the undo entry the call in progress has kept, if it has kept one.
    var journaled: String? { Self.note?.value }

    /// Puts the card a call attached into the chat's stream, and tells the model it is there so it does not say the same in text.
    private func shown(_ note: Note) -> String {
        guard let card = note.card else { return "" }
        trace.report(child: .widget(id: "w" + UUID().uuidString.prefix(6).lowercased(), tree: card.tree, fallback: card.fallback))
        return "\n[A card with this result is shown to the user. Do not repeat it in text.]"
    }

    /// `ask` returns what to show the user, or nil when this call only reads. A tool that passes no `ask` is unclassified and gets the strictest prompt.
    /// `scope`, read after `ask`, limits what "always allow" covers. `reads` false marks a call that does more than read and has its own gates, so an external caller's read card does not stand in for them.
    public nonisolated(nonsending) func run(_ tool: String, _ action: String, _ detail: String = "",
             ask: (() async throws -> Ask?)? = nil,
             scope: () -> String? = { nil },
             reads: Bool = true,
             _ body: () async throws -> String) async throws -> String {
        var bodyRisk: Risk?
        do {
            return try await trace.run(tool, [action, detail].filter { !$0.isEmpty }.joined(separator: " "), summary: { $0 }) {
                try Task.checkCancellation()
                guard calls.withLock({ $0 += 1; return $0 }) <= (TurnClock.current?.toolCalls ?? Self.callLimit) else {
                    throw ChatError.invalidRequest("Tool call limit for this turn reached. Summarize progress for the user.")
                }
                var asked = try await ask?() ?? (ask == nil ? Ask("Run \(tool) \(action) \(detail)", .system) : nil)
                if asked == nil, askReads, reads, Self.grantHeld.contains(tool) { asked = Ask("Read your \(tool) data: \(action) \(detail)", .read) }
                guard let asked else {
                    let note = Note()
                    let result = try await Self.$note.withValue(note, operation: { bodyRisk = .read; return try await body() })
                    return results.spilling(result) + shown(note)
                }
                if readOnly, asked.risk != .read { throw ChatError.invalidRequest("The user asked for no changes this turn, so nothing was changed. Describe the change in chat instead.") }
                for destination in asked.destinations { try await sentinel(destination, via: tool) }
                let authorization = try await approver.authorize(ApprovalRequest(tool: tool, action: action, summary: asked.card, risk: asked.risk,
                                                                                 inWorkspace: asked.workspace && undo != nil, scope: scope(), askEveryTime: asked.askEveryTime, alwaysAsk: asked.alwaysAsk != nil, taskID: taskID, caller: caller, shownRisk: asked.shownRisk))
                let note = Note()
                let result: String
                do { result = try await Self.$note.withValue(note, operation: { bodyRisk = asked.risk; return try await body() }) }
                catch {
                    await approver.finish(authorization, error: error.localizedDescription, undo: note.value)
                    throw error
                }
                await approver.finish(authorization, error: nil, undo: note.value ?? (asked.risk.isHighStakes ? "none" : nil))
                return results.spilling(result) + (note.value.map { "\n[Undo with id \($0)]" } ?? "") + shown(note)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let declined: Bool = if case ChatError.declined = error { true } else { false }
            ToolTrace.CallScope.current?.fail(strikes: !declined, refused: declined)
            let reason = Page.clip(error.localizedDescription, 400)
            if declined { return reason }
            guard let bodyRisk else { return "Not run: \(reason)" }
            return "\(tool) \(action) failed: \(reason)" + (bodyRisk == .read ? "" : "\nThe effects may be unknown. Re-read the current state before retrying.")
        }
    }
}

package typealias Ask = ToolGate.Ask

package enum Page {
    package static let characters = 6000

    /// One window of `text`, with a hint when more follows.
    package static func text(_ text: String, offset: Int?, limit: Int = characters) -> String {
        let start = max(offset ?? 0, 0)
        guard start < text.count else { return text.isEmpty ? "(empty)" : "(no more text; length \(text.count))" }
        let from = text.index(text.startIndex, offsetBy: start)
        let to = text.index(from, offsetBy: limit, limitedBy: text.endIndex) ?? text.endIndex
        let rest = text.distance(from: to, to: text.endIndex)
        let window = String(text[from..<to])
        return rest > 0 ? window + "\n[more available: \(rest) characters left. Call again with offset=\(start + window.count)]" : window
    }

    /// One window of lines, each bounded, with a hint when more follows.
    package static func lines(_ lines: [String], offset: Int?, size: Int = 40, empty: String = "No results.", limit: Int = characters) -> String {
        guard !lines.isEmpty else { return empty }
        let start = max(offset ?? 0, 0)
        guard start < lines.count else { return "No more results (total \(lines.count))." }
        // Stops at the character limit, and the hint resumes after the last line shown, so no line is skipped.
        var rows: [String] = []
        var used = 0
        for line in lines[start..<min(start + size, lines.count)] {
            let row = line.count > 240 ? String(line.prefix(240)) + "…" : line
            if !rows.isEmpty, used + row.count + 1 > limit { break }
            rows.append(row); used += row.count + 1
        }
        let end = start + rows.count
        let body = rows.joined(separator: "\n")
        return end < lines.count ? body + "\n[showing \(start + 1)-\(end) of \(lines.count). More available: call again with offset=\(end)]" : body
    }

    package static func clip(_ text: String, _ limit: Int) -> String { text.count > limit ? String(text.prefix(limit)) + "…" : text }
}

extension String {
    package var nonEmpty: String? { let trimmed = trimmingCharacters(in: .whitespacesAndNewlines); return trimmed.isEmpty ? nil : trimmed }
}

extension ToolGate {
    /// Keeps what puts the change back. The change is made already and cannot wait for this, so a journal that cannot be written is logged and the change simply has no undo.
    package func keepUndo(_ tool: String, _ summary: String, _ recipe: UndoEntry.Recipe) async {
        do { try await journal(tool, summary, recipe) } catch { RickLog.error("Could not keep an undo for \(tool): \(error.localizedDescription)") }
    }

    /// Shows `items` as a list card under `title`. One that is too big for the pill goes to the chat on its own.
    package func showList(_ title: String, _ items: [WidgetNode.Item], fallback: String = "") {
        guard !items.isEmpty else { return }
        var list = WidgetNode(.list)
        list.items = items
        if let card = try? WidgetTree(root: WidgetNode(.card, text: title, children: [list])) { attach(card, fallback: fallback) }
    }
}

extension Optional where Wrapped == String {
    package var nonEmpty: String? { self?.nonEmpty }
}
