import Foundation
import RChat
import RStore

extension ChatStore {
    private static let moveMessages = 6, moveCharacters = 300

    /// Keeps a background task's note in the chat that started it, and on screen when that chat is open.
    func keepNote(_ step: ToolStep, in segment: String) {
        let earlier = lastNote
        lastNote = Task {
            await earlier?.value
            do {
                let id = try await sessions.append(role: .assistant, content: [.tool(step)], status: .complete, to: segment)
                if segment == activeSegmentID { messages.append(DisplayMessage(id: id, role: .assistant, reply: Reply(blocks: [.tool(step)], end: .complete))) }
            } catch { errorText = Self.storageFailure(error) }
        }
    }

    /// Moves a topic out of `segment` into a side chat that starts from the lines about it, and leaves a link in `segment`. O(messages in segment).
    func moveTopic(_ topic: String, keywords: [String], from segment: String) async {
        let lines = await sessions.messages(inSegment: segment).filter { $0.kind == "chat" && !$0.content.isTaskReport }.compactMap { message -> (user: Bool, text: String)? in
            message.transcriptMessage?.plainText.nonBlank.map { (message.role == .user, String($0.prefix(Self.moveCharacters))) }
        }
        let about = lines.filter { line in keywords.contains { line.text.localizedCaseInsensitiveContains($0) } }
        let brief = "Moved from an earlier chat. The lines that matter:\n" + (about.isEmpty ? lines : about).suffix(Self.moveMessages).map { ($0.user ? "You: " : "Rick: ") + $0.text }.joined(separator: "\n")
        do {
            let side = try await sessions.createSideChat(title: topic, brief: brief)
            let link = "Moved [\(topic)](\(DeepLink.chat(side).url.absoluteString)) to its own side chat."
            let id = try await sessions.append(role: .assistant, content: [.text(link)], status: .complete, to: segment)
            if segment == activeSegmentID { messages.append(DisplayMessage(id: id, role: .assistant, reply: Reply(text: link))) }
        } catch { errorText = Self.storageFailure(error) }
    }
}

private extension String {
    var nonBlank: String? { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self }
}
