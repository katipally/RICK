import Testing
@testable import RPower

@Test func theHelperTakesOnlyBoundedLeases() {
    #expect(LidHelperRules.acceptsLease(1))
    #expect(LidHelperRules.acceptsLease(LidHelperRules.longestLease))
    for refused in [0, -1, LidHelperRules.longestLease + 1, Int.max, Int.min] { #expect(!LidHelperRules.acceptsLease(refused), "\(refused)") }
}

@Test func pmsetOutputIsReadFromItsSleepDisabledLine() {
    let on = "System-wide power settings:\n SleepDisabled\t\t1\nCurrently in use:\n standby              1\n"
    let off = "System-wide power settings:\n SleepDisabled\t\t0\n"
    #expect(LidHelperRules.sleepDisabled(pmsetOutput: on))
    #expect(!LidHelperRules.sleepDisabled(pmsetOutput: off))
    #expect(!LidHelperRules.sleepDisabled(pmsetOutput: "Currently in use:\n standby 1\n"))
    #expect(!LidHelperRules.sleepDisabled(pmsetOutput: " SleepDisabledX 1\n SleepDisabled 0\n"))
    #expect(!LidHelperRules.sleepDisabled(pmsetOutput: " SleepDisabled\n"))
    #expect(!LidHelperRules.sleepDisabled(pmsetOutput: ""))
}
