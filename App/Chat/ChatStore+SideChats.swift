import Foundation
import RChat
import RHome
import RStore

extension ChatStore {
    private static let moveMessages = 6, moveCharacters = 300
    /// How many of the thread's newest messages a topic is looked for in.
    private static let moveLookback = 400

    /// Keeps a background task's note where its result belongs, and on screen when that chat is open.
    func keepNote(_ step: ToolStep, for task: TaskRecord) {
        let earlier = lastNote
        lastNote = Task {
            await earlier?.value
            do {
                let home = try await noteHome(for: task)
                var step = step
                if let from = home.fromDay.flatMap(SessionManager.dayLabel) { step.argument += " (from \(from))" }
                let id = try await sessions.append(role: .assistant, content: [.tool(step)], status: .complete, to: home.segmentID)
                if home.segmentID == activeSegmentID { messages.append(DisplayMessage(id: id, role: .assistant, reply: Reply(blocks: [.tool(step)], end: .complete))) }
            } catch { errorText = Self.storageFailure(error) }
        }
    }

    /// A routine's result goes to its own thread, or its agent's when it has one, and never to the day chat. Anything else goes to the side chat or today's day chat it came from, or to today's day chat from a past day's.
    private func noteHome(for task: TaskRecord) async throws -> SessionManager.ResultHome {
        if task.origin == Routine.origin, task.conversation == nil, let routine = try? await core.routineStore.routineID(of: task.id) {
            if let agent = AgentProfiles.current.first(where: { $0.routineID == routine }) { return SessionManager.ResultHome(segmentID: try await sessions.agentThread(id: agent.id), fromDay: nil) }
            if let found = try? await core.routineStore.routine(routine) { return SessionManager.ResultHome(segmentID: try await sessions.routineThread(id: routine, name: found.name), fromDay: nil) }
        }
        return try await sessions.resultHome(origin: task.conversation)
    }

    /// Moves a topic out of `segment` into a side chat that starts from the lines about it, and leaves a link in `segment`. O(moveLookback).
    func moveTopic(_ topic: String, keywords: [String], from segment: String) async {
        let lines = await sessions.recentMessages(inSegment: segment, limit: Self.moveLookback).filter { $0.kind == "chat" && !$0.content.isTaskReport }.compactMap { message -> (user: Bool, text: String)? in
            guard let said = message.transcriptMessage else { return nil }
            // A person's row keeps only what they typed: its whole text would carry an attached file's body into the side chat as a "You:" line.
            return (message.role == .user ? said.content.typedWords : said.plainText).nonBlank.map { (message.role == .user, String($0.prefix(Self.moveCharacters))) }
        }
        let about = lines.filter { line in keywords.contains { line.text.localizedCaseInsensitiveContains($0) } }
        // Rick's lines are quoted blocks of their own, so the side chat never reads an address Rick repeated from a page as one the person typed.
        let brief: [ContentBlock] = [.text("Moved from an earlier chat. The lines that matter:")] + (about.isEmpty ? lines : about).suffix(Self.moveMessages).map { .text($0.user ? "You: " + $0.text : QuotedText.marker + "Rick: " + $0.text) }
        do {
            let side = try await sessions.createSideChat(title: topic, parent: segment)
            try await sessions.append(role: .user, content: brief, status: .complete, to: side)
            let link = "Moved [\(topic)](\(DeepLink.chat(side).url.absoluteString)) to its own side chat."
            let id = try await sessions.append(role: .assistant, content: [.text(link)], status: .complete, to: segment)
            if segment == activeSegmentID { messages.append(DisplayMessage(id: id, role: .assistant, reply: Reply(text: link))) }
        } catch { errorText = Self.storageFailure(error) }
    }
}

private extension String {
    var nonBlank: String? { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self }
}
