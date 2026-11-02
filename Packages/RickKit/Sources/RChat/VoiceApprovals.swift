import Foundation
import Observation
import RHome

/// What a person said to a read-back. Only a whole utterance that is exactly one approving word approves; "no, confirm" and "yes no" are unclear.
public enum SpokenAnswer: Equatable, Sendable {
    case confirm, deny, unclear

    private static let approving: Set<String> = ["confirm", "yes", "approve"]
    private static let denying: Set<String> = ["deny", "no", "stop", "cancel"]

    public init(heard: String) {
        var said = heard.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = said.last, last.isPunctuation || last.isWhitespace { said.removeLast() }
        self = Self.approving.contains(said) ? .confirm : Self.denying.contains(said) ? .deny : .unclear
    }
}

/// Rewrites text for the ear: no secrets, no full paths, no web addresses beyond the host, no markup, and a bounded length.
public enum SpokenText {
    public struct Line: Equatable, Sendable {
        public var text: String
        /// False when something was hidden or cut, so what was heard is not everything that will happen.
        public var complete: Bool
    }

    private static let url = try! NSRegularExpression(pattern: #"https?://[^\s'"<>)\]]+"#)
    private static let path = try! NSRegularExpression(pattern: #"(?<![\w.])(?:~|\.{1,2})?(?:/[^/\s'"`,;)\]]+)+/?"#)
    private static let link = try! NSRegularExpression(pattern: #"\[([^\]]*)\]\([^)]*\)"#)
    private static let fence = try! NSRegularExpression(pattern: "```.*?```", options: [.dotMatchesLineSeparators])
    private static let marks = try! NSRegularExpression(pattern: #"(?m)^\s*(?:[-*+>]|#{1,6}|\d+\.)\s+|[`*_]{1,3}"#)

    /// Replaces each match with `with(whole match, group 1)`. Back to front, so earlier ranges stay valid. O(n).
    private static func replace(_ expression: NSRegularExpression, in text: String, _ with: (String, String) -> String) -> String {
        var out = text
        for match in expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range, in: text) else { continue }
            let group = match.numberOfRanges > 1 ? Range(match.range(at: 1), in: text).map { String(text[$0]) } : nil
            out.replaceSubrange(range, with: with(String(text[range]), group ?? ""))
        }
        return out
    }

    private static let destinations = ["to ", "into ", "as ", "write ", "save ", "create ", "overwrite "]

    /// A folder or file under `home` said from the home folder down, so two folders with the same name are told apart. Nil when it is elsewhere or too deep to say.
    private static func fromHome(_ path: String, home: String) -> String? {
        let below = path.hasPrefix("~/") ? path.dropFirst(2) : path.hasPrefix(home + "/") ? path.dropFirst(home.count + 1) : nil
        guard let parts = below?.split(separator: "/"), !parts.isEmpty, parts.count <= 5, !parts.contains(where: { $0.hasPrefix(".") }) else { return nil }
        return (["home"] + parts).joined(separator: ", ")
    }

    /// One line of prose made safe to say. A path where something will be put is said from the home folder down; when that cannot be said whole the line is incomplete.
    /// O(n) in the line length.
    static func speakable(_ line: String, home: String = NSHomeDirectory()) -> Line {
        let words = line.split(separator: " ", omittingEmptySubsequences: false).map { SecretGuard.looksSecret(String($0)) ? nil : String($0) }
        var text = words.map { $0 ?? "a hidden value" }.joined(separator: " ")
        if SecretGuard.looksSecret(text) { return Line(text: "something I will not read aloud", complete: false) }
        text = replace(url, in: text) { whole, _ in URL(string: whole)?.host ?? "a link" }
        let puts = destinations.contains { text.lowercased().hasPrefix($0) }
        var whole = !words.contains { $0 == nil }
        text = replace(path, in: text) { found, _ in
            let last = found.split(separator: "/").last.map(String.init) ?? "a folder"
            guard puts else { return last }
            if let said = fromHome(found, home: home) { return said }
            whole = false
            return last
        }
        return Line(text: text, complete: whole)
    }

    private static func clip(_ text: String, to limit: Int) -> (text: String, cut: Bool) {
        guard text.count > limit else { return (text, false) }
        let head = text.prefix(limit)
        return (String(head.lastIndex(where: \.isWhitespace).map { head[..<$0] } ?? head).trimmingCharacters(in: .whitespaces), true)
    }

    /// What Rick says before it listens for a yes: every line of the card up to its first blank line, so the command, recipient or destination is heard,
    /// not only the title. Text after the blank line (a mail body, file contents) stays on screen. Code over several lines is never read, so it cannot be approved by voice.
    /// A routine's prompt will run later on its own, so it is never approved by voice. It never says a secret or a full path.
    public static func readBack(_ request: ApprovalRequest, key: String, limit: Int = 240, home: String = NSHomeDirectory()) -> Line {
        let lines = (request.summary.components(separatedBy: "\n\n").first ?? "").split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let parts = lines.map { speakable($0, home: home) }
        let verbatim = lines.first?.hasSuffix(":") == true && lines.count > 2
        let spoken = Line(text: parts.reduce("") { $0.isEmpty ? $1.text : $0 + ($0.hasSuffix(":") ? " " : ". ") + $1.text },
                          complete: parts.allSatisfy(\.complete) && !verbatim && lines.last?.hasSuffix("…") != true && request.tool != "routines" && !(request.tool == "claude" && request.action == "edit"))
        let clipped = clip(spoken.text, to: limit)
        let body = clipped.text.trimmingCharacters(in: CharacterSet(charactersIn: ".:; "))
        guard spoken.complete, !clipped.cut else {
            return Line(text: "\(body), and more. I cannot read all of this aloud, so check the screen. Hold \(key) and say deny to stop it.", complete: false)
        }
        return Line(text: "\(body). Hold \(key) and say confirm, or say deny.", complete: true)
    }

    /// A reply as it is said: code blocks and links shortened, markup dropped, secrets and paths removed, long replies cut with a pointer to the screen. Nil when nothing is left.
    public static func reply(_ text: String, limit: Int = 600) -> String? {
        var plain = replace(fence, in: text) { _, _ in " a code block " }
        plain = replace(link, in: plain) { _, label in label }
        plain = replace(marks, in: plain) { _, _ in "" }
        let sentence = plain.split(separator: "\n").map { speakable($0.trimmingCharacters(in: .whitespaces)).text }.filter { !$0.isEmpty }.joined(separator: ". ")
        let clipped = clip(sentence, to: limit)
        guard !clipped.text.isEmpty else { return nil }
        return clipped.cut ? clipped.text + ". The rest is on screen." : clipped.text
    }
}

/// Speaks text. A new `speak` replaces whatever is being said, so a reply never talks over a read-back.
@MainActor
public protocol SpeechOutput: AnyObject {
    /// True when the text was said to its end. False when it was cut off or this Mac could not speak it.
    func speak(_ text: String) async -> Bool
    func stop()
}

/// Reads each approval back and takes a spoken answer through the same approver as the notch, the command line and the phone.
/// The first answer wins, so a late spoken one is stale. Voice only ever allows once, and only after the whole read-back was heard.
@MainActor @Observable
public final class VoiceApprovals {
    public enum Status: Equatable, Sendable { case idle, reading(String), waiting(String, until: Date) }

    public private(set) var status = Status.idle { didSet { if status == .idle { exchange = nil } } }
    /// What the card of `request` shows of the spoken exchange: what Rick said, and what it heard once the person spoke.
    public private(set) var exchange: (request: ApprovalRequest, said: String, heard: String?)?
    private let approver: Approver
    private let speech: any SpeechOutput
    private let canHear: () -> Bool
    private let keyLabel: () -> String
    private let window: Duration
    @ObservationIgnored private var queue: [PendingApproval] = []
    @ObservationIgnored private var current: String?
    @ObservationIgnored private var mayApprove = false
    @ObservationIgnored private var task: Task<Void, Never>?

    /// `canHear` is true only when voice is on and the microphone and speech recognition can work, so nothing is read when no answer could come back.
    /// A request nobody answers aloud within `window` after its read-back is denied.
    public init(approver: Approver, speech: any SpeechOutput, canHear: @escaping () -> Bool, keyLabel: @escaping () -> String, window: Duration = .seconds(25)) {
        self.approver = approver; self.speech = speech; self.canHear = canHear; self.keyLabel = keyLabel; self.window = window
    }

    public func start() { approver.observe { [weak self] in self?.change($0) } }

    /// The approval a spoken answer would go to, or nil while nothing is waiting for one.
    public var waitingID: String? { if case .waiting(let id, _) = status { id } else { nil } }

    /// Applies what was heard to approval `id`. Returns a line to show when the answer did not settle it.
    public func heard(_ text: String, for id: String) -> String? {
        guard waitingID == id else { return "That was already answered." }
        exchange?.heard = text
        let answer = SpokenAnswer(heard: text)
        if answer == .confirm, !mayApprove { return "I could not read all of it aloud. Check the screen." }
        switch approver.answer(id, answer == .confirm ? .allowOnce : .deny, by: .voice) {
        case .staleApproval: return "That was already answered."
        case .accepted: return answer == .unclear ? "Didn't understand, so I denied it." : nil
        }
    }

    /// The person gave up speaking, or the microphone failed. The approval stays open for the other surfaces.
    public func abandon(_ id: String) {
        guard current == id else { return }
        task?.cancel()
        current = nil
        status = .idle
        next()
    }

    private func change(_ change: Approver.Change) {
        switch change {
        case .requested(let pending):
            queue.append(pending)
            next()
        case .resolved(let id):
            queue.removeAll { $0.id == id }
            guard current == id else { return }
            task?.cancel()
            current = nil
            status = .idle
            speech.stop()
            next()
        }
    }

    private func next() {
        guard current == nil else { return }
        while !queue.isEmpty {
            let pending = queue.removeFirst()
            guard canHear() else { continue }
            current = pending.id
            status = .reading(pending.id)
            task = Task { await run(pending) }
            return
        }
    }

    private func run(_ pending: PendingApproval) async {
        let line = SpokenText.readBack(pending.request, key: keyLabel())
        exchange = (pending.request, line.text, nil)
        let said = await speech.speak(line.text)
        guard !Task.isCancelled, current == pending.id else { return }
        guard said else { current = nil; status = .idle; return next() }
        mayApprove = line.complete
        status = .waiting(pending.id, until: Date.now.addingTimeInterval(Double(window.components.seconds)))
        try? await Task.sleep(for: window)
        guard !Task.isCancelled, current == pending.id else { return }
        approver.answer(pending.id, .deny, by: .timeout)
    }
}

/// Speaks a reply when the message that caused it was spoken. A new message, the hold key, or turning voice off cuts it off.
@MainActor
public final class SpokenReplies {
    private let speech: any SpeechOutput
    private let enabled: () -> Bool
    private var voiceRun: Int?
    private var spoken = 0
    private var active: Int?

    public init(speech: any SpeechOutput, enabled: @escaping () -> Bool) { self.speech = speech; self.enabled = enabled }

    /// A spoken message was sent while the chat was on run `run`; its reply is the one to say.
    public func sentByVoice(after run: Int) { voiceRun = run }

    /// The chat is idle on run `run` with `reply` as its newest answer. Says it only if a spoken message started a run since.
    public func settled(run: Int, reply: String?) {
        guard let started = voiceRun, started != run else { return }
        voiceRun = nil
        guard enabled(), let reply, let line = SpokenText.reply(reply) else { return }
        spoken += 1
        let mine = spoken
        active = mine
        Task {
            _ = await speech.speak(line)
            if active == mine { active = nil }
        }
    }

    /// Stops only a reply of its own, never a read-back that began since.
    public func cutOff() {
        guard active != nil else { return }
        active = nil
        speech.stop()
    }
}
