import AppIntents
import Foundation
import Observation
import RHome
import RStore

/// Tells the system which chat is open in the notch, so Siri and Spotlight can suggest coming back to it. It is current while the notch shows a chat and
/// invalidated when the notch closes or the chat is replaced or deleted.
///
/// It is not offered to other devices: chats stay on this Mac, so another Mac has nothing to open, and the title would leave it for nothing.
@MainActor
final class ChatHandoff {
    nonisolated static let activityType = "com.katipally.rick.chat"
    nonisolated static let idKey = "chat"

    private var activity: NSUserActivity?
    private var following: Task<Void, Never>?

    static func activity(for summary: SessionManager.SegmentSummary) -> NSUserActivity {
        let link = DeepLink.chat(summary.id).url.absoluteString
        let made = NSUserActivity(activityType: activityType)
        made.title = SecretGuard.looksSecret(summary.displayTitle) ? String(localized: "Conversation") : summary.displayTitle
        made.userInfo = [idKey: summary.id]
        made.persistentIdentifier = link
        made.targetContentIdentifier = link
        made.appEntityIdentifier = EntityIdentifier(for: ChatEntity.self, identifier: summary.id)
        made.isEligibleForHandoff = false
        made.isEligibleForSearch = false
        return made
    }

    func follow(_ chat: ChatStore, in manager: NotchScreenManager) {
        following = Task { [weak self] in
            for await (id, open) in Observations({ (chat.activeSegmentID, manager.isNotchOpen) }) {
                guard let self, !Task.isCancelled else { return }
                await show(open ? id : nil, sessions: chat.sessions)
            }
        }
    }

    func stop() {
        following?.cancel()
        activity?.invalidate()
        activity = nil
    }

    private func show(_ id: String?, sessions: SessionManager) async {
        var summary: SessionManager.SegmentSummary?
        if let id { summary = await sessions.segment(id) }
        activity?.invalidate()
        activity = summary.map(Self.activity(for:))
        activity?.becomeCurrent()
    }
}
