import Observation
import RChat

/// Follows the chat's phase for as long as the app runs: a finished run's reply goes to `replies`, and `idle` runs once the chat is idle.
/// Cutting speech off is not done here, since a message that started the run has already registered it; `ChatStore.onUserSend` and the hold key do that.
@MainActor
func watchReplies(of chat: ChatStore, through replies: SpokenReplies, idle: @escaping @MainActor () -> Void = {}) {
    withObservationTracking { _ = chat.phase } onChange: {
        Task { @MainActor in
            if chat.phase == .idle {
                replies.settled(run: chat.runID, reply: chat.endedCleanly || chat.endedAtLimit ? chat.latestAssistant?.reply.spoken : nil)
                idle()
            }
            watchReplies(of: chat, through: replies, idle: idle)
        }
    }
}

/// Hands `speech.isSpeaking` to `follow` now and each time it changes, for as long as the app runs.
@MainActor
func watchSpeaking(of speech: any SpeechOutput, _ follow: @escaping @MainActor (Bool) -> Void) {
    let speaking = withObservationTracking { speech.isSpeaking } onChange: {
        Task { @MainActor in watchSpeaking(of: speech, follow) }
    }
    follow(speaking)
}
