import RChat

/// Starts and ends listening without a held key. A tap of the push-to-talk key toggles it: while Rick speaks it cuts the speech and listens,
/// while it listens it sends early. The microphone does not open while Rick speaks, so Rick does not hear itself, unless Speak over Rick is on: then `AmbientListener` watches for the person talking over Rick and calls `bargedIn`.
/// With conversation mode on, it also reopens once after a spoken reply, so a back and forth needs no key at all.
/// A task's spoken question reopens it once too when tap to talk is on, so the answer can be spoken.
@MainActor
final class HandsFreeController {
    /// How long after Rick stops speaking before the microphone opens, so the end of the speech is not heard as the person.
    static let settle = Duration.milliseconds(300)

    private let voice: VoiceController
    private let replies: SpokenReplies
    private let settings: () -> HandsFreeSettings
    private let approvalsIdle: () -> Bool
    private let chatIdle: () -> Bool
    private let canHear: () -> Bool
    private let now: () -> ContinuousClock.Instant
    /// Ends the reply being said along with its speech. Without it, only the speech is cut.
    var interrupt: (() -> Void)?
    private var spokeAt: ContinuousClock.Instant?
    private var armed = false
    private var forQuestion = false
    private var opening: Task<Void, Never>?

    init(voice: VoiceController, replies: SpokenReplies, settings: @escaping () -> HandsFreeSettings, approvalsIdle: @escaping () -> Bool,
         chatIdle: @escaping () -> Bool, canHear: @escaping () -> Bool, now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.voice = voice; self.replies = replies; self.settings = settings; self.approvalsIdle = approvalsIdle
        self.chatIdle = chatIdle; self.canHear = canHear; self.now = now
    }

    private func cut() { if let interrupt { interrupt() } else { replies.cutOff() } }

    var canOpenMic: Bool { !replies.isSpeaking && approvalsIdle() && voice.phase != .finishing }

    /// The push-to-talk key was tapped.
    func tapped() {
        let current = settings()
        guard current.enabled, current.trigger == "tap" else { return }
        toggle()
    }

    /// Someone spoke over Rick. The speech is cut and the microphone opens at once, with no settle: the voice heard is theirs, not the tail of the reply.
    func bargedIn() {
        guard settings().bargeInActive, replies.isSpeaking else { return }
        replies.cutOff()
        spokeAt = nil
        open(noSpeech: settings().conversationWindow, allowed: { [weak self] in self?.settings().bargeInActive == true })
    }

    /// "Hey Rick" was heard. `saying` is whatever followed it, which starts the request.
    func woke(saying seed: String) {
        guard settings().wakeWord else { return }
        if replies.isSpeaking { cut() }
        spokeAt = nil
        open(noSpeech: settings().conversationWindow, seed: seed, allowed: { [weak self] in self?.settings().wakeWord == true })
    }

    /// A message was sent, so a reply to it is not a conversation turn yet.
    func userSent() { disarm(); opening?.cancel() }

    /// Rick finished saying what it had queued. In conversation mode this is the cue to listen.
    func finishedSpeaking() {
        spokeAt = now()
        forQuestion = replies.asked
        armed = replies.replied || forQuestion
        reopenIfDue()
    }

    /// The chat went idle. A reply that was already said to its end leaves nothing else to wait for.
    func chatBecameIdle() { reopenIfDue() }

    private func toggle() {
        switch voice.phase {
        case .preparing, .listening: voice.finish()
        case .finishing: return
        case .idle, .notice:
            if replies.isSpeaking { cut(); spokeAt = now() }
            open(noSpeech: nil)
        }
    }

    private func disarm() { armed = false; replies.consumeFollowUp() }

    private func reopenWanted() -> Bool {
        let current = settings()
        return current.conversationMode || forQuestion && current.enabled
    }

    private func reopenIfDue() {
        guard armed, reopenWanted(), canHear(), chatIdle(), !voice.isActive, !replies.isSpeaking else { return }
        let ready = approvalsIdle()
        disarm()
        if ready { open(noSpeech: settings().conversationWindow) }
    }

    /// Opens the microphone once it is allowed; a window passed in closes quietly when nothing is said in it.
    /// `allowed` replaces the check that a tap or a conversation turn makes, for a caller with its own setting.
    private func open(noSpeech: Duration?, seed: String = "", allowed: (() -> Bool)? = nil) {
        opening?.cancel()
        let wait = spokeAt.map { Self.settle - (now() - $0) } ?? .zero
        opening = Task { [weak self] in
            if wait > .zero { try? await Task.sleep(for: wait) }
            guard let self, !Task.isCancelled, canOpenMic, canHear(), voice.phase == .idle || voice.phase == .notice,
                  allowed?() ?? (noSpeech == nil ? settings().enabled : reopenWanted() && chatIdle()) else { return }
            let endpoint = settings().endpoint
            voice.begin(source: .click, endpointing: noSpeech.map { Endpointer(quiet: endpoint, noSpeech: $0) } ?? Endpointer(quiet: endpoint), seed: seed)
        }
    }
}
