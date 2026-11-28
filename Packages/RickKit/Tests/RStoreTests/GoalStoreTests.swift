import Foundation
import GRDB
import Testing
@testable import RStore

private let noon = try! Date("2026-11-02T12:00:00Z", strategy: .iso8601)

@Test func aGoalsProgressFollowsItsMilestonesThenWhatTheUserSaid() async throws {
    let store = GoalStore(database: try .inMemory())
    let steps = try await store.create(GoalDraft(title: "Run 10k", milestones: ["5k", "7k", "10k"]), now: noon)
    #expect(steps.progress == 0 && steps.nextMilestone?.title == "5k")
    let ticked = try await store.toggleMilestone(steps.id, at: 0, now: noon)
    #expect(ticked.progress == 1.0 / 3 && ticked.nextMilestone?.title == "7k")
    await #expect(throws: GoalError.self) { try await store.checkIn(steps.id, note: nil, percent: 50, done: [], now: noon) }
    let named = try await store.checkIn(steps.id, note: "felt good", percent: nil, done: ["2", "10K"], now: noon)
    #expect(named.progress == 1 && named.checkNote == "felt good" && named.checkedAt == noon)
    let plain = try await store.create(GoalDraft(title: "Read more"), now: noon)
    #expect(try await store.checkIn(plain.id, note: nil, percent: 40, done: [], now: noon).progress == 0.4)
}

@Test func aCadenceMakesOneCheckInReminderThatFollowsTheGoal() async throws {
    let database = try RickDatabase.inMemory()
    let (store, routines) = (GoalStore(database: database), RoutineStore(database: database))
    let goal = try await store.create(GoalDraft(title: "Learn Swift", cadence: .weekly), now: noon)
    let id = try #require(goal.routineID)
    let reminder = try #require(try await routines.routine(id))
    #expect(reminder.action == .remind && reminder.repeats && reminder.isLive)
}

@Test func pausingOrFinishingRemovesTheCheckInAndResumingBringsItBack() async throws {
    let database = try RickDatabase.inMemory()
    let (store, routines) = (GoalStore(database: database), RoutineStore(database: database))
    let goal = try await store.create(GoalDraft(title: "Learn Swift", cadence: .daily), now: noon)
    let first = try #require(goal.routineID)
    let paused = try await store.setStatus(goal.id, .paused, now: noon)
    #expect(paused.routineID == nil)
    #expect(try await routines.routine(first) == nil)
    let resumed = try await store.setStatus(goal.id, .active, now: noon)
    #expect(try await routines.routine(try #require(resumed.routineID)) != nil)
    try await store.remove(goal.id)
    #expect(try await routines.routine(try #require(resumed.routineID)) == nil)
}

@Test func aProposalChangesNothingUntilAcceptedAndKeepsDoneStepsByTitle() async throws {
    let store = GoalStore(database: try .inMemory())
    let goal = try await store.create(GoalDraft(title: "Ship v1", milestones: ["Design", "Build"]), now: noon)
    _ = try await store.toggleMilestone(goal.id, at: 0, now: noon)
    let waiting = try await store.propose(goal.id, GoalProposal(title: "Ship v1.1", milestones: ["Design", "Build", "Test"], reason: "Testing was missing"), now: noon)
    #expect(waiting.title == "Ship v1" && waiting.milestones.count == 2 && waiting.proposal?.milestones?.count == 3)
    let rejected = try await store.resolve(goal.id, accepting: false, now: noon)
    #expect(rejected.proposal == nil && rejected.title == "Ship v1")
    _ = try await store.propose(goal.id, GoalProposal(milestones: ["Design", "Build", "Test"]), now: noon)
    let accepted = try await store.resolve(goal.id, accepting: true, now: noon)
    #expect(accepted.milestones == [GoalMilestone("Design", done: true), GoalMilestone("Build"), GoalMilestone("Test")])
    await #expect(throws: GoalError.self) { try await store.resolve(goal.id, accepting: true, now: noon) }
}

@Test func theDeadlineIsAmberUnderThreeDaysAndRedWhenPast() {
    var goal = Goal(id: "g", title: "t", why: nil, targetAt: noon.addingTimeInterval(4 * 86_400), status: .active, manualProgress: 0, milestones: [], cadence: .none, routineID: nil, links: [],
                    proposal: nil, checkedAt: nil, checkNote: nil, createdAt: noon, updatedAt: noon)
    #expect(goal.deadline(now: noon) == .ahead)
    goal.targetAt = noon.addingTimeInterval(2 * 86_400)
    #expect(goal.deadline(now: noon) == .soon)
    goal.targetAt = noon.addingTimeInterval(-1)
    #expect(goal.deadline(now: noon) == .overdue)
    goal.status = .done
    #expect(goal.deadline(now: noon) == .none)
}

@Test func aGoalChangeQueuesItsRecordForSync() async throws {
    let database = try RickDatabase.inMemory()
    let store = GoalStore(database: database)
    let goal = try await store.create(GoalDraft(title: "Sync me"), now: noon)
    let queued = try await database.reader.read { try String.fetchAll($0, sql: "SELECT record_name FROM sync_outbox WHERE record_type = 'Goal'") }
    #expect(queued == ["goal-" + goal.id])
}
