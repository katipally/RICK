import Foundation
import Observation
import RCore
import RPhone

/// Says Rick's reply aloud, sentence by sentence as the thread writes it, for a message the person dictated: the phone's counterpart of the Mac's `SpokenReplies`.
/// One at a time: a new message, a read-aloud, a voice conversation, dictation, an interruption such as a call, or Stop cuts it off. The reply stays on screen either way.
/// The audio session is taken when the first sentence is ready, not when the message is sent, so other audio is not paused while Rick is still working.
@MainActor @Observable
final class ReplySpeaker {
    static let shared = ReplySpeaker()

    let speech = SpeechSynth()
    /// True from the moment a sentence is queued until the last one was said or cut off.
    var isSpeaking: Bool { speech.isSpeaking }

    /// What the thread shows of the turn: the reply row that did not exist before it, and the thread's status.
    private struct Snapshot: Equatable, Sendable {
        var replyID: String?
        var text: String
        var status: ThreadStatus

        @MainActor init(_ thread: ThreadModel, excluding earlier: Set<String>) {
            let row = thread.rows.last { $0.kind == .rick && !earlier.contains($0.id) }
            (replyID, text, status) = (row?.id, row?.text ?? "", thread.status)
        }
    }

    /// How long a sent message may go without the turn showing any sign of running. Not measured.
    private static let startLimit = Duration.seconds(15)

    @ObservationIgnored private var run: Task<Void, Never>?
    @ObservationIgnored private var events: Task<Void, Never>?
    @ObservationIgnored private var epoch = 0
    @ObservationIgnored private var playing = false
    /// The turn showed a sign of running, which the watchdog waits for.
    @ObservationIgnored private var begun = false

    /// Speaks the reply that follows from now in `thread`, ignoring the replies `earlier` already shown. Call it just before the message is sent.
    func follow(_ thread: ThreadModel, excluding earlier: Set<String>) {
        stop()
        ReadAloud.shared.stop()
        begun = false
        let generation = epoch
        events = Task { [weak self] in
            for await event in VoiceAudio.events() {
                switch event {
                case .interrupted, .outputLost, .servicesReset: self?.stop()
                case .interruptionEnded: break
                }
            }
        }
        run = Task { [weak self] in
            await self?.say(thread, excluding: earlier)
            if let self, epoch == generation { stop() }
        }
    }

    func stop() {
        epoch += 1
        run?.cancel()
        events?.cancel()
        (run, events) = (nil, nil)
        speech.stop()
        if playing {
            playing = false
            VoiceAudio.endPlayback()
        }
    }

    private func say(_ thread: ThreadModel, excluding earlier: Set<String>) async {
        var stream = SpokenStream()
        var latest = ""
        var inStep = false
        let watchdog = Task { [weak self] in
            try? await Task.sleep(for: Self.startLimit)
            guard !Task.isCancelled, let self, !begun else { return }
            stop()
        }
        defer { watchdog.cancel() }
        for await snapshot in Observations({ [thread] in Snapshot(thread, excluding: earlier) }) {
            guard !Task.isCancelled else { return }
            begun = begun || snapshot.status.isRunning || snapshot.replyID != nil
            guard begun else { continue }
            let step: Bool
            if case .step = snapshot.status { step = true } else { step = false }
            if step, !inStep { stream.toolStarted() }
            inStep = step
            if snapshot.text != latest {
                latest = snapshot.text
                guard await queue(stream.accept(snapshot: latest)) else { return }
            }
            if !snapshot.status.isRunning { break }
        }
        guard !Task.isCancelled, await queue(stream.settle(with: latest)) else { return }
        if speech.isSpeaking { _ = await speech.drained() }
    }

    /// False when the audio session could not be taken, which ends the reading.
    private func queue(_ pieces: [String]) async -> Bool {
        guard !pieces.isEmpty else { return true }
        if !playing {
            playing = true
            do { try await VoiceAudio.beginPlayback() } catch { return false }
            guard !Task.isCancelled else { return false }
        }
        for piece in pieces { speech.enqueue(piece) }
        return true
    }
}
