import Observation
import RChat

/// Follows the chat's phase for as long as the app runs: a finished run's reply goes to `replies`, and a new run cuts a spoken one off.
@MainActor
func watchReplies(of chat: ChatStore, through replies: SpokenReplies) {
    withObservationTracking { _ = chat.phase } onChange: {
        Task { @MainActor in
            if chat.phase == .idle { replies.settled(run: chat.runID, reply: chat.endedCleanly ? chat.latestAssistant?.text : nil) } else { replies.cutOff() }
            watchReplies(of: chat, through: replies)
        }
    }
}
