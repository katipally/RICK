import RChat
import RStore
import Testing
@testable import REngine

@Test func aRoutineWithNoLimitsTakesTheStandardBudget() {
    #expect(Engine.routineBudget(RoutineOptions()) == nil)
    #expect(Engine.routineBudget(RoutineOptions(notify: .silent, retries: 2, goalID: "g")) == nil, "only a token or time limit changes the budget")
}

@Test func aTokenLimitReplacesTheTurnsOutputCapAndNothingElse() throws {
    let budget = try #require(Engine.routineBudget(RoutineOptions(tokens: 5_000)))
    var expected = TurnBudget.standard
    expected.outputTokens = 5_000
    #expect(budget == expected)
}

@Test func aTimeLimitSetsOneTurnsWallClockAndLongerRunsChainTurnsAtTheLongRunLimit() throws {
    #expect(try #require(Engine.routineBudget(RoutineOptions(minutes: 4))).wallClock == .seconds(240))
    #expect(try #require(Engine.routineBudget(RoutineOptions(minutes: RoutineOptions.longRunMinutes))).wallClock == .seconds(RoutineOptions.longRunMinutes * 60))
    #expect(try #require(Engine.routineBudget(RoutineOptions(minutes: 24 * 60))).wallClock == .seconds(RoutineOptions.longRunMinutes * 60), "a day-long job still runs one turn at a time")
}

@Test func bothLimitsApplyTogether() throws {
    let budget = try #require(Engine.routineBudget(RoutineOptions(tokens: 2_000, minutes: 3)))
    #expect(budget.outputTokens == 2_000 && budget.wallClock == .seconds(180) && budget.rounds == TurnBudget.standard.rounds)
}
