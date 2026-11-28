import Foundation

public struct ToolStep: Sendable, Codable, Equatable, Identifiable {
    public enum Status: String, Sendable, Codable { case running, done, failed, denied
        /// Cut short by a stop or interrupt, so it never finished on its own.
        case cancelled

        /// A status a newer build wrote reads as failed, so a downgrade still loads the row.
        public init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .failed
        }
    }
    public var id: String
    public var name: String
    public var argument: String
    public var status: Status
    public var result: String
    public var duration: TimeInterval?
    /// The model's real call, so a later turn can replay it as a call and its result. Rows saved before this existed have none and replay as a text note.
    public var call: Call?

    /// What the model sent and read for this step: the call's own tool name and arguments JSON as sent, and its result text, redacted and cut, with no pictures.
    public struct Call: Sendable, Codable, Equatable {
        public var name: String
        public var arguments: String
        public var result: String
        public init(name: String, arguments: String, result: String) { self.name = name; self.arguments = arguments; self.result = result }
    }

    public init(id: String = UUID().uuidString, name: String, argument: String = "", status: Status = .running,
                result: String = "", duration: TimeInterval? = nil, call: Call? = nil) {
        self.id = id; self.name = name; self.argument = argument
        self.status = status; self.result = result; self.duration = duration; self.call = call
    }
}

extension ToolStep {
    public static let reportPrefix = "task-report:"
    public var isTaskReport: Bool { id.hasPrefix(Self.reportPrefix) }
    /// A step the person made by tapping a card, kept beside the words that say what it did. It reaches the model as the call it was, but is not a reply of its own.
    public static let cardActionPrefix = "card-action:"
    public var isCardAction: Bool { id.hasPrefix(Self.cardActionPrefix) }

    /// Tools whose output Rick itself writes, holding nothing a web page, sender, server, app or program wrote. A tool missing here, including one added later, counts as outside content.
    /// A result that says "untrusted" counts as outside whatever its tool, so a plan check that quotes screen text still does.
    private static let ownContentTools: Set<String> = ["memory", "memory_edit", "apps", "read_skill", "notify", "update_plan", "system", "settings", "models", "card", "board", "wait_until", "ask_user", "agents", "generate_image", "goals", "react"]
    /// Tools that are the person's own content for these actions only. Any other action, or none, counts as outside content: a routine's runs and a task's status and result carry what that work read.
    private static let ownContentActions: [String: Set<String>] = ["shortcuts": ["list"], "reminders": ["create"],
                                                                   "schedule": ["add", "list", "cancel", "enable", "disable", "edit"],
                                                                   "task": ["start", "crew", "steer", "stop", "track", "update", "finish"]]
    private static let readingActions: Set<String> = ["read", "list", "search"]

    /// Whether the model saw text this step took from outside: a page, a sender, a shared list, a program's output or a file beyond `Rick/`.
    public var readsOutsideContent: Bool {
        if result.localizedCaseInsensitiveContains("untrusted") { return true }
        let parts = argument.split(separator: " ", maxSplits: 1).map(String.init)
        if let own = Self.ownContentActions[name] { return !own.contains(parts.first ?? "") }
        if name != "files" { return !Self.ownContentTools.contains(name) }
        guard Self.readingActions.contains(parts.first ?? "") else { return false }
        return !Self.inWorkFolder(parts.count > 1 ? parts[1] : "")
    }

    /// Relative paths start at home, so only `Rick/` there is Rick's own. A clipped path may hide a `..`, so it is outside.
    private static func inWorkFolder(_ raw: String) -> Bool {
        let home = NSHomeDirectory() + "/"
        var path = raw
        if path.hasPrefix("~/") { path.removeFirst(2) } else if path.hasPrefix(home) { path.removeFirst(home.count) }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return !raw.hasSuffix("…") && parts.first == "Rick" && !parts.contains("..")
    }
}

public enum ToolStepEvent: Sendable, Equatable {
    /// A nested agent's lifecycle, carried with the tool steps so it stays ordered with them.
    case child(RickEvent)
    case started(id: String, name: String, argument: String)
    case finished(id: String, status: ToolStep.Status, result: String, duration: TimeInterval)
}

public enum ReplyPart: Sendable, Equatable {
    case text(String)
    case tool(ToolStep)
    case widget(WidgetCard)
    /// A picture the reply made. `name` holds its description, which stands in for it when the file is gone.
    case image(ImageSource)
}

extension [ReplyPart] {
    /// Tool steps that ended on their own, done or failed, which a stopped reply's note counts. Running and cancelled steps are not.
    public var finishedSteps: Int {
        count { if case .tool(let step) = $0 { step.status != .running && step.status != .cancelled } else { false } }
    }
}

/// How a reply ended. `nil` on a `Reply` means it is still streaming.
public enum ReplyEnd: Sendable, Equatable {
    case complete, stopped, interrupted, cutOff
    /// The turn used up its budget (rounds, tool calls, tokens or time) or stopped repeating itself, so the work may be unfinished.
    case limited
    case failed(String)
    /// The model could not be reached or is not ready. The text is what the person reads.
    case unavailable(String)
}

/// An assistant reply as ordered text segments and tool steps. Model text arrives
/// as cumulative snapshots; a tool step closes the text before it so later text
/// lands after the step.
public struct Reply: Sendable, Equatable {
    public private(set) var parts: [ReplyPart] = []
    /// The model's reasoning, shown apart from the answer.
    public private(set) var thinking = ""
    public private(set) var end: ReplyEnd?
    /// The budget limit that ended the turn, while the reply is live. A reply read back from the store has none.
    public private(set) var limit: TurnLimit?
    /// What the model was sent for this reply, kept so the next turn repeats it byte for byte. Only a reply that ran to its end has one.
    public private(set) var replay: Replay?
    /// The provider a message row records for the model that answered, such as `apple-local` or `anthropic`. Nil until known, and on rows saved before it was recorded.
    public private(set) var provider: String?
    /// Where this reply's text starts in the turn's snapshots: past the text of the replies it continues.
    public private(set) var origin = 0
    /// UTF-8 length of the newest snapshot, and the prefix of it that closed segments already hold.
    private var seen = 0
    private var committed = 0
    private var thinkingCommitted = 0

    public init() {}

    /// A fresh reply for what the model says next in the same turn. Its snapshots are cumulative, so this one skips what this reply holds.
    public func continued() -> Reply {
        var next = Reply()
        next.seen = seen; next.committed = seen; next.origin = seen; next.thinkingCommitted = thinkingCommitted + thinking.count; next.provider = provider
        return next
    }

    public init(text: String) {
        apply(snapshot: text)
        end = .complete
    }

    public init(blocks: [ContentBlock], end: ReplyEnd?, provider: String? = nil) {
        self.provider = provider
        for block in blocks {
            switch block {
            case .text(let text) where !text.isEmpty: parts.append(.text(text))
            case .tool(let step): parts.append(.tool(step))
            case .widget(let card): parts.append(.widget(card))
            case .image(let source): parts.append(.image(source))
            case .thinking(let text, _): thinking += text
            case .replay(let replay): self.replay = replay
            default: break
            }
        }
        self.end = end
        if end == .stopped || end == .interrupted { relabelLegacyStops() }
    }

    /// Rows saved before `cancelled` stored a step cut off by a stop as failed with the stop's own words. Only those exact words qualify, so a real failure still counts.
    private mutating func relabelLegacyStops() {
        let marker = Self.stopReason(end)
        for index in parts.indices {
            guard case .tool(var step) = parts[index], step.status == .failed, step.result == marker else { continue }
            step.status = .cancelled
            parts[index] = .tool(step)
        }
    }

    /// Where the reply ran, in the words the person reads, or nil when the provider is unknown.
    public var ranOn: String? {
        switch provider {
        case "apple-local": String(localized: "On device", bundle: .module, comment: "Where a reply was answered, shown under it")
        case "apple-pcc": String(localized: "Private Cloud", bundle: .module, comment: "Where a reply was answered, shown under it")
        case "anthropic": String(localized: "Your key, Claude", bundle: .module, comment: "Where a reply was answered, shown under it")
        case "google": String(localized: "Your key, Gemini", bundle: .module, comment: "Where a reply was answered, shown under it")
        case "openai": String(localized: "Your key, OpenAI", bundle: .module, comment: "Where a reply was answered, shown under it")
        case "minimax": String(localized: "Your key, MiniMax", bundle: .module, comment: "Where a reply was answered, shown under it")
        case "openrouter": String(localized: "Your key, OpenRouter", bundle: .module, comment: "Where a reply was answered, shown under it")
        case "custom": String(localized: "Your server", bundle: .module, comment: "Where a reply was answered, shown under it")
        default: nil
        }
    }

    public var text: String {
        parts.reduce(into: "") { if case .text(let text) = $1 { $0 += text } }
    }

    /// What a voice reads: the reply's text, or when it has none, the words that stand in for its cards. Text that comes with a card is not read with it, since the card's words say the same.
    public var spoken: String {
        let said = text
        return said.isEmpty ? parts.compactMap { if case .widget(let card) = $0 { card.fallback } else { nil } }.joined(separator: "\n") : said
    }

    /// What the person has undone in this reply, as the cards first reported it. The reply's own words were written before that and no longer hold.
    public var reverted: [String] { parts.compactMap { if case .widget(let card) = $0 { card.reverted } else { nil } } }

    /// Notes that the person undid what card `id` reported as `words`. False when this reply has no such card.
    @discardableResult
    public mutating func markReverted(card id: String, _ words: String) -> Bool {
        guard let index = parts.lastIndex(where: { if case .widget(let card) = $0 { card.id == id } else { false } }), case .widget(var card) = parts[index] else { return false }
        card.reverted = words
        parts[index] = .widget(card)
        return true
    }

    public var blocks: [ContentBlock] {
        var blocks: [ContentBlock] = thinking.isEmpty ? [] : [.thinking(thinking, signature: nil)]
        blocks += parts.map { part -> ContentBlock in
            switch part {
            case .text(let text): .text(text)
            case .tool(let step): .tool(step)
            case .widget(let card): .widget(card)
            case .image(let source): .image(source)
            }
        }
        switch end {
        case .failed(let message), .unavailable(let message): blocks.append(.failure(message))
        default: break
        }
        if let replay { blocks.append(.replay(replay)) }
        return blocks
    }

    public mutating func apply(snapshot: String) {
        seen = snapshot.utf8.count
        let start = snapshot.utf8.index(snapshot.utf8.startIndex, offsetBy: min(committed, seen))
        let live = Self.withoutTraceLines(String(snapshot[start...]))
        // A snapshot that ends before the open segment began is a reply cut short after it was shown: the segment goes.
        guard !live.isEmpty else { if case .text = parts.last { parts.removeLast() }; return }
        if case .text = parts.last { parts[parts.count - 1] = .text(live) } else { parts.append(.text(live)) }
    }

    /// Tool steps come only from executed tool events. A line of model text in the shape of a replayed step note, `[Rick log: ...]` or `(Used files write x -> result)`, is a fabricated trace and is dropped.
    /// A last line still streaming that has opened one of those shapes is held back too, so it never flashes. O(characters).
    static func withoutTraceLines(_ text: String) -> String {
        guard text.contains("Used ") || text.contains("[Rick log") else { return text }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let kept = lines.enumerated().filter { index, line in
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[Rick log") { return false }
            if line.hasPrefix("(Used ") { return !(line.hasSuffix(")") || index == lines.count - 1) }
            return !(line.hasPrefix("Used ") && line.contains(" -> "))
        }
        return kept.count == lines.count ? text : kept.map(\.element).joined(separator: "\n")
    }

    public mutating func apply(thinking snapshot: String) { thinking = String(snapshot.dropFirst(thinkingCommitted)) }

    /// Folds one event of a task's stream. Live and replayed streams give the same reply: a delta continues the open segment like a longer snapshot would.
    public mutating func apply(_ event: RickEvent) {
        switch event {
        case .textSnapshot(let text): apply(snapshot: text)
        case .textDelta(let text):
            seen += text.utf8.count
            guard !text.isEmpty else { return }
            // Taking the segment out first leaves its storage uniquely held, so the append is in place.
            if case .text(var open)? = parts.last { parts.removeLast(); open += text; parts.append(.text(Self.withoutTraceLines(open))) } else { parts.append(.text(Self.withoutTraceLines(text))) }
        case .thinkingSnapshot(let text): apply(thinking: text)
        case .thinkingDelta(let text): thinking += text
        case .toolStarted(let name, _, let id?, let argument): apply(ToolStepEvent.started(id: id, name: name, argument: argument ?? ""))
        case .toolFinished(_, let id?, let status?, let result, let ms):
            apply(ToolStepEvent.finished(id: id, status: status, result: result ?? "", duration: Double(ms ?? 0) / 1000))
        case .widget(let id, let tree, let fallback):
            committed = seen
            parts.append(.widget(WidgetCard(id: id, tree: tree, fallback: fallback)))
        case .image(let source):
            committed = seen
            parts.append(.image(source))
        case .widgetUpdate(let id, let patch, let fallback):
            guard let index = parts.lastIndex(where: { if case .widget(let card) = $0 { card.id == id } else { false } }), case .widget(let card) = parts[index],
                  let next = try? card.applying(patch, fallback: fallback) else { return }
            parts[index] = .widget(next)
        case .answered(_, let provider): self.provider = provider
        case .toolDetail(let id, let name, let arguments, let result, let status):
            let call = ToolStep.Call(name: name, arguments: arguments, result: result)
            let status = status ?? Self.status(of: call)
            guard let index = parts.lastIndex(where: { if case .tool(let step) = $0 { step.id == id } else { false } }),
                  case .tool(var step) = parts[index] else {
                guard var step = Self.untraced(id: id, call, status) else { return }
                step.call = call
                committed = seen
                parts.append(.tool(step))
                return
            }
            step.call = call
            if step.status == .done, status == .blocked { (step.status, step.result) = (.denied, Self.blockedWords) }
            parts[index] = .tool(step)
        case .cutOff: if end == nil { finish(.cutOff) }
        case .turnStats(_, let reached, _): limit = reached
        case .failed(let message): if end == nil { finish(.failed(message)) }
        case .turnEnded(_, let outcome):
            guard end == nil else { return }
            let reason: ReplyEnd = switch outcome {
            case .cancelled?: .stopped
            case .interrupted?: .interrupted
            case .failed?, .modelUnavailable?: .failed(Self.didNotFinish)
            case .limitReached?: .limited
            default: .complete
            }
            finish(reason)
        default: break
        }
    }

    public mutating func apply(_ event: ToolStepEvent) {
        switch event {
        case .child: break
        case .started(let id, let name, let argument):
            committed = seen
            parts.append(.tool(ToolStep(id: id, name: name, argument: argument)))
        case .finished(let id, let status, let result, let duration):
            guard let index = parts.lastIndex(where: { if case .tool(let step) = $0 { step.id == id } else { false } }),
                  case .tool(var step) = parts[index] else { return }
            step.status = status; step.result = result; step.duration = duration
            parts[index] = .tool(step)
        }
    }

    private static let notGranted = "effect: automation_not_granted"
    private static var blockedWords: String { String(localized: "blocked: per-app control off", bundle: .module, comment: "Why a tool step did not run, shown on its row") }

    /// How a call ended when its event carries no status, as events saved before it was recorded do: read from the shapes its result text took then.
    private static func status(of call: ToolStep.Call) -> ToolCallStatus {
        let first = call.result.prefix { !$0.isNewline }
        return first.hasPrefix(notGranted) ? .blocked : first.hasPrefix(call.name + " failed") ? .failed : .ok
    }

    /// A call refused or failed before its tool traced a step, such as per-app control being off, has no row of its own. Its recorded status still says so, so the person sees Rick tried.
    private static func untraced(id: String, _ call: ToolStep.Call, _ status: ToolCallStatus) -> ToolStep? {
        let argument = Self.argumentLabel(call.arguments)
        let first = call.result.prefix { !$0.isNewline }
        let reason = first.components(separatedBy: " Tell the user").first ?? String(first)
        let words = first.hasPrefix(call.name + " failed") ? String(reason.dropFirst(call.name.count + 1)) : reason
        switch status {
        case .ok: return nil
        case .blocked: return ToolStep(id: id, name: call.name, argument: argument, status: .denied, result: blockedWords)
        case .refused: return ToolStep(id: id, name: call.name, argument: argument, status: .denied, result: words)
        case .failed: return ToolStep(id: id, name: call.name, argument: argument, status: .failed, result: words)
        }
    }

    /// The words a traced row would show for a call: its action, app and target, read from the arguments JSON.
    private static func argumentLabel(_ json: String) -> String {
        guard let fields = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else { return "" }
        let words = ["action", "app", "command", "to", "query", "id"].compactMap { (fields[$0] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let line = words.joined(separator: " ")
        return line.count > 160 ? String(line.prefix(160)) + "…" : line
    }

    private static var didNotFinish: String { String(localized: "Did not finish", bundle: .module, comment: "Why a reply or a tool step ended without finishing") }

    /// Keeps of each text part only `shown[index]`, what the person saw of it. A text part missing from `shown`, or of which nothing was seen, goes away; tool steps, cards and pictures stay.
    /// Returns whether anything was cut. O(parts + text).
    @discardableResult
    public mutating func cut(toShown shown: [Int: String]) -> Bool {
        let kept = parts.enumerated().compactMap { index, part -> ReplyPart? in
            guard case .text(let text) = part else { return part }
            guard let seen = shown[index], !seen.isEmpty, text.utf8.starts(with: seen.utf8) else { return nil }
            return .text(seen)
        }
        guard kept != parts else { return false }
        parts = kept
        replay = nil
        return true
    }

    /// Keeps `replay` with the reply when it ended as the model left it. A stopped, interrupted or failed reply may hold a call without its result, so it replays from its text.
    public mutating func attach(_ replay: Replay?) {
        switch end {
        case .complete?, .limited?, .cutOff?: self.replay = replay
        default: break
        }
    }

    private static func stopReason(_ end: ReplyEnd?) -> String {
        switch end {
        case .interrupted?: String(localized: "Interrupted", bundle: .module, comment: "Result of a tool step that was still running when the reply was interrupted")
        case .stopped?: String(localized: "Stopped", bundle: .module, comment: "Result of a tool step that was still running when the person stopped the reply")
        default: didNotFinish
        }
    }

    /// Closes the reply. A step still running can no longer finish, so it ends as failed.
    public mutating func finish(_ end: ReplyEnd) {
        let cancelled = end == .stopped || end == .interrupted
        let reason = Self.stopReason(end)
        for index in parts.indices {
            guard case .tool(var step) = parts[index], step.status == .running else { continue }
            step.status = cancelled ? .cancelled : .failed; step.result = reason
            parts[index] = .tool(step)
        }
        self.end = end
    }
}

extension ReplyEnd {
    public var outcome: TaskOutcome {
        switch self {
        case .complete, .cutOff: .completed
        case .stopped: .cancelled
        case .interrupted: .interrupted
        case .limited: .limitReached
        case .failed: .failed
        case .unavailable: .modelUnavailable
        }
    }

    /// The events that close a task's stream with this ending.
    public var closing: [RickEvent] {
        var events: [RickEvent] = []
        switch self {
        case .failed(let message), .unavailable(let message): events.append(.failed(message: message))
        default: break
        }
        if self == .cutOff { events.append(.cutOff) }
        return events + [.turnEnded(status: outcome.status, outcome: outcome)]
    }
}
