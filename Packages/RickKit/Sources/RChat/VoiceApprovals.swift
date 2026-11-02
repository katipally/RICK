import Foundation
import Observation
import RCore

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
        let line = SpokenText.readBack(tool: pending.request.tool, action: pending.request.action, summary: pending.request.summary, key: keyLabel())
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
