import Foundation
import FoundationModels
import RChat
import RHome
import RStore

@Generable public enum GoalsAction: String, Sendable { case list, create, update, check_in, complete, step, work }

@Generable public struct GoalsArguments: Sendable {
    @Guide(description: "list first for any id. update only proposes a plan change; the user accepts it in Goals") public var action: GoalsAction
    @Guide(description: "From list. Needed by update, check_in and complete") public var id: String?
    @Guide(description: "create: the goal in a few words. update: the proposed new title") public var title: String?
    @Guide(description: "create or update: why it matters to the user, in their words") public var why: String?
    @Guide(description: "create or update: target date, such as 2026-12-31 or in 3 months") public var by: String?
    @Guide(description: "create or update: the steps in order, separated by semicolons. update replaces the whole list") public var steps: String?
    @Guide(description: "create or update: how often Rick asks for progress: none, daily or weekly") public var cadence: String?
    @Guide(description: "check_in: what the user said about their progress. update: why you propose the change") public var note: String?
    @Guide(description: "check_in: progress from 0 to 100, only for a goal with no steps") public var percent: Int?
    @Guide(description: "check_in: the steps the user finished, as numbers from 1 or words of their titles, separated by semicolons") public var done: String?
    @Guide(description: "create: the id of the promise or follow-up this goal comes from") public var from: String?
    @Guide(description: "step: the step, as a number from 1 or words of its title") public var step: String?
    @Guide(description: "step: done, blocked or open. note says what happened or what is in the way") public var state: String?
    @Guide(description: "work: how often a routine works on the goal, one step each time: daily, weekdays, weekly, every 6h, or off to stop it") public var repeats: String?
}

/// What the user is working toward over weeks. The user's own words create a goal, record a check-in and finish it; the model's plan changes only wait on the goal for the user to accept, so it never rewrites the steps itself.
public struct GoalsTool: Tool, ReadOnlyCall {
    public let name = "goals"
    public let description = "Goals the user works toward over weeks. create when they say make this a goal; check_in records progress they report; complete when finished. To change a plan, update proposes it and the user accepts it in the Goals tab. step marks one step done or blocked with a note. work schedules a routine that advances the goal one step at a time."
    static let outsideReason = "This chat holds a web page, mail, file, screen text or other outside content, so Rick asks before changing the user's goals."
    let gate: ToolGate
    let store: GoalStore
    let calendar: Calendar
    let now: @Sendable () -> Date

    public init(gate: ToolGate, store: GoalStore, calendar: Calendar, now: @escaping @Sendable () -> Date) {
        self.gate = gate; self.store = store; self.calendar = calendar; self.now = now
    }

    public func isReadOnly(_ a: GoalsArguments) -> Bool { a.action == .list }

    public func call(arguments a: GoalsArguments) async throws -> String {
        let (draft, proposal) = (Planned<GoalDraft>(), Planned<GoalProposal>())
        return try await gate.run(name, a.action.rawValue, Page.clip(a.title.nonEmpty ?? a.id ?? "", 60), ask: { try await ask(a, draft, proposal) }) {
            switch a.action {
            case .list: return try await list()
            case .create:
                let made = try await store.create(try draft.take(), now: now())
                return "Goal \(made.id) added: \(Page.clip(made.title, 120)).\(made.cadence == .none ? "" : " Rick asks how it is going \(made.cadence.rawValue) with a reminder.") Tell the user."
            case .update:
                let held = try await store.propose(try needID(a), try proposal.take(), now: now())
                return "Proposed a change to \(held.id). Nothing changed yet: it waits in the Goals tab for the user to accept. Tell them."
            case .check_in:
                let moved = try await store.checkIn(try needID(a), note: a.note.nonEmpty, percent: a.percent, done: Self.parts(a.done), now: now())
                return "Recorded for \(summary(moved))"
            case .complete:
                let finished = try await store.setStatus(try needID(a), .done, now: now())
                return "Marked done: \(Page.clip(finished.title, 120))."
            case .step:
                let marked = try await store.markStep(try needID(a), a.step.nonEmpty ?? "", as: try stepState(a), note: a.note.nonEmpty, now: now())
                return "Recorded for \(summary(marked))"
            case .work:
                let id = try needID(a)
                if a.repeats.nonEmpty?.lowercased() == "off" { try await store.stopWork(id); return "Stopped the routine that works on \(id)." }
                let routine = try await store.startWork(id, schedule: try schedule(a), now: now(), system: calendar.timeZone)
                return "Routine \(routine.id) works on goal \(id), one step each time it runs and only while the user is idle. Tell the user."
            }
        }
    }

    // MARK: asking

    private func ask(_ a: GoalsArguments, _ draft: Planned<GoalDraft>, _ proposal: Planned<GoalProposal>) async throws -> Ask? {
        let outside = TrustSeed.isAnyOutsideInContext ? Self.outsideReason : nil
        switch a.action {
        case .list: return nil
        case .create:
            guard let title = a.title.nonEmpty else { throw ChatError.invalidRequest("Give title, the goal in a few words.") }
            let made = draft.keep(GoalDraft(title: title, why: a.why.nonEmpty, targetAt: try target(a.by), milestones: Self.parts(a.steps), cadence: try cadence(a) ?? .none, links: a.from.nonEmpty.map { [$0] } ?? []))
            var lines = ["Add goal “\(Page.clip(made.title, 120))”"]
            if let by = made.targetAt { lines.append("By: \(calendar.compact(by, time: false))") }
            if !made.milestones.isEmpty { lines.append("Steps: " + made.milestones.joined(separator: "; ")) }
            if made.cadence != .none { lines.append("Rick will ask how it is going \(made.cadence.rawValue).") }
            return Ask(lines.joined(separator: "\n"), .reversibleWrite, alwaysAsk: outside)
        case .update:
            // Nothing the goal holds changes until the person accepts, so this asks nothing; a turn that may change nothing still refuses it.
            if gate.readOnly { throw ChatError.invalidRequest("The user asked for no changes this turn, so nothing was proposed. Describe the change in chat instead.") }
            _ = try await found(a)
            _ = proposal.keep(GoalProposal(title: a.title.nonEmpty, why: a.why.nonEmpty, targetAt: try target(a.by), milestones: a.steps.nonEmpty.map { Self.parts($0) }, cadence: try cadence(a), reason: a.note ?? "", proposedAt: now()))
            return nil
        case .check_in:
            let goal = try await found(a)
            let said = [a.note.nonEmpty, a.percent.map { "\($0)%" }, a.done.nonEmpty.map { "done: \($0)" }].compactMap { $0 }.joined(separator: "; ")
            guard !said.isEmpty else { throw ChatError.invalidRequest("Give what to record: note, percent or done.") }
            return Ask("Update goal “\(Page.clip(goal.title, 120))”\n\(Page.clip(said, 300))", .reversibleWrite, alwaysAsk: outside)
        case .complete:
            let goal = try await found(a)
            return Ask("Mark goal “\(Page.clip(goal.title, 120))” done", .reversibleWrite, alwaysAsk: outside)
        case .step:
            let goal = try await found(a)
            guard a.step.nonEmpty != nil else { throw ChatError.invalidRequest("Give step, a number from 1 or words of its title.") }
            return Ask("Mark a step of goal “\(Page.clip(goal.title, 120))” \(try stepState(a).rawValue)\n\(Page.clip(a.note.nonEmpty ?? a.step.nonEmpty ?? "", 300))", .reversibleWrite, alwaysAsk: outside)
        case .work:
            let goal = try await found(a)
            if a.repeats.nonEmpty?.lowercased() == "off" { return Ask("Stop working on goal “\(Page.clip(goal.title, 120))” on a schedule", .reversibleWrite) }
            let schedule = try schedule(a)
            return Ask("Add a routine that works on goal “\(Page.clip(goal.title, 120))”, one step each time, \(schedule.summary(in: calendar.timeZone)).\nIt runs on its own, only while you are idle and outside quiet hours, marks steps done or blocked, and only proposes plan changes. Anything that needs an approval waits for you.", .system, askEveryTime: true)
        }
    }

    // MARK: acting

    private func list() async throws -> String {
        let goals = try await store.list()
        guard !goals.isEmpty else { return "No goals yet." }
        return goals.map { goal in
            let by = goal.targetAt.map { "by " + calendar.compact($0, time: false) }
            let next = goal.nextMilestone.map { "next: " + Page.clip($0.title, 60) }
            let checkIns = goal.cadence == .none ? nil : "check-ins \(goal.cadence.rawValue)"
            let waiting = goal.proposal == nil ? nil : "a plan change waits for the user"
            let fields: [String?] = [goal.id, goal.status.rawValue, "\(Int(goal.progress * 100))%", by, next, checkIns, waiting, Page.clip(goal.title, 80)]
            return fields.compactMap { $0 }.joined(separator: " | ")
        }.joined(separator: "\n")
    }

    private func summary(_ goal: Goal) -> String {
        "\(goal.id): \(Page.clip(goal.title, 80)), \(Int(goal.progress * 100))%" + (goal.nextMilestone.map { ", next: " + Page.clip($0.title, 60) } ?? "") + "."
    }

    private func needID(_ a: GoalsArguments) throws -> String {
        guard let id = a.id.nonEmpty else { throw ChatError.invalidRequest("Give id from list.") }
        return id
    }

    private func found(_ a: GoalsArguments) async throws -> Goal {
        let id = try needID(a)
        guard let goal = try await store.goal(id) else { throw ChatError.invalidRequest("No goal has the id \(id).") }
        return goal
    }

    /// A day with no time is the end of that day, so a goal due Friday is not late on Friday.
    private func target(_ text: String?) throws -> Date? {
        guard let text = text.nonEmpty else { return nil }
        let span = try DateParser(calendar: calendar, now: now()).parse(text)
        let date = span.hasTime ? span.start : span.end
        guard date > now() else { throw ChatError.invalidRequest("That date has already passed.") }
        return date
    }

    private func stepState(_ a: GoalsArguments) throws -> GoalStepState {
        guard let state = GoalStepState(rawValue: a.state.nonEmpty?.lowercased() ?? "done") else { throw ChatError.invalidRequest("state takes done, blocked or open.") }
        return state
    }

    /// The words `schedule` reads for a repeat, at 10:00 in the person's zone, so work lands in the day and not at midnight.
    private func schedule(_ a: GoalsArguments) throws -> RoutineSchedule {
        guard let words = a.repeats.nonEmpty else { throw ChatError.invalidRequest("Give repeats: daily, weekdays, weekly or every 6h.") }
        let start = calendar.date(bySettingHour: 10, minute: 0, second: 0, of: now()) ?? now()
        return try RoutineSchedule.fromWords(words, at: start, zone: calendar.timeZone)
    }

    private func cadence(_ a: GoalsArguments) throws -> GoalCadence? {
        guard let word = a.cadence.nonEmpty?.lowercased() else { return nil }
        guard let cadence = GoalCadence(rawValue: word) else { throw ChatError.invalidRequest("cadence takes none, daily or weekly.") }
        return cadence
    }

    private static func parts(_ text: String?) -> [String] {
        (text ?? "").split { $0 == ";" || $0.isNewline }.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}
