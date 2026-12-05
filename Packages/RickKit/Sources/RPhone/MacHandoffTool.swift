import Foundation
import FoundationModels
import RChat
import RCore
import RToolsCore

@Generable public struct MacHandoffArguments: Sendable {
    @Guide(description: "Everything the Mac needs, written as a complete brief: the goal, the apps, files and people it names, and what finished looks like. The Mac cannot ask you questions, only the user.")
    public var goal: String
    @Guide(description: "One sentence that says what must be true for this to count as done.")
    public var doneWhen: String?
}

/// The phone's one way to reach the Mac: the model hands over a brief, and a Mac task record is written for the Mac to claim. Every outward action the Mac then takes asks the Mac's own approver,
/// so queuing the brief is not itself an approval: it is a reversible write inside the person's own account.
public struct MacHandoffTool: Tool {
    public static let toolName = "mac"
    /// Part of the cached prompt prefix: changing a word costs every device a cache write.
    public let name = MacHandoffTool.toolName
    public let description = "Hands work to the user's Mac and returns at once with a task id. Use it for anything that needs the Mac itself: using or looking at apps and windows, files and folders on the Mac, Mail, Messages, running commands, the browser, or anything your own tools here cannot do. Do not use it for answering questions, remembering, web lookups, notes, plans, the calendar or reminders, which you do yourself. Write a complete brief, because the Mac cannot ask you follow-up questions. After you call it, say in one short sentence what you handed off. The Mac reports back in this chat when it is done, so do not wait, poll or call it again for the same work."
    static let presenceWait = Duration.seconds(2)
    let gate: ToolGate
    let work: any MacWorking
    let conversation: String

    public init(gate: ToolGate, work: any MacWorking, conversation: String) { self.gate = gate; self.work = work; self.conversation = conversation }

    public func call(arguments a: MacHandoffArguments) async throws -> String {
        var macs: [MacPresenceView]?
        return try await gate.run(name, "handoff", Page.clip(a.goal, 60), ask: {
            guard a.goal.nonEmpty != nil else { throw ChatError.invalidRequest("Give goal, a complete brief for the Mac.") }
            macs = await presence()
            if let macs, macs.isEmpty { throw SoftFailure("No Mac is connected to this iCloud account yet, so this needs a Mac that has Rick open. Tell the user that, and that nothing was done.") }
            return Ask("Hand this to your Mac: " + Page.clip(a.goal, 200), .reversibleWrite, workspace: true)
        }) {
            let task = try await work.request(goal: a.goal, doneWhen: a.doneWhen.nonEmpty, conversation: conversation)
            // The first line is the step the chat stores, which its Mac work card joins to the live task by the prefix.
            return "task:\(task)\n" + Self.result(of: macs?.max { $0.lastSeen < $1.lastSeen }, task: task)
        }
    }

    /// What the model reads once the record is written. It never says the Mac has begun: only the Mac can say that, in its own report. A queued task's card offers to run it on the phone, so the model says so.
    static func result(of mac: MacPresenceView?, task id: String) -> String {
        let task = "Task \(id)."
        let card = "Tell the user it waits for the Mac and that its card here lets them run it on the iPhone instead."
        guard let mac else { return "Queued for your Mac. \(task) It starts when the Mac picks it up and reports back here. \(card)" }
        switch mac.state {
        case .online, .onBattery, .lowPower: return "Handed to \(mac.name). \(task) It reports back here when it is done."
        case .asleep, .notRunning, .unknown:
            return "Queued for \(mac.name), which looks asleep (last seen \(mac.lastSeen.formatted(.relative(presentation: .named, unitsStyle: .wide)))). \(task) It starts when the Mac wakes and reports back here. \(card)"
        }
    }

    /// The Macs this account has shown, or nil when the work tables are slow to answer: the hand-off is still queued then, because a record can wait and a refusal cannot.
    private func presence() async -> [MacPresenceView]? {
        await withTaskGroup(of: [MacPresenceView]?.self) { group in
            group.addTask { for await snapshot in work.snapshots() { return snapshot.macs }; return nil }
            group.addTask { try? await Task.sleep(for: Self.presenceWait); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
