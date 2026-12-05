import Foundation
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

@Test func theHelperRefusesAClosedLidPastTheCutoffs() {
    let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    #expect(LidHelperRules.refusal(PowerSnapshot(percent: 80, onBattery: false, lowPower: true), onBatterySince: nil, now: now) == nil)
    #expect(LidHelperRules.refusal(PowerSnapshot(percent: 31, onBattery: true, lowPower: false), onBatterySince: now, now: now) == nil)
    #expect(LidHelperRules.refusal(PowerSnapshot(percent: 30, onBattery: true, lowPower: false), onBatterySince: now, now: now) != nil)
    #expect(LidHelperRules.refusal(PowerSnapshot(percent: 80, onBattery: true, lowPower: false), onBatterySince: now.addingTimeInterval(-1_800), now: now) != nil)
    #expect(LidHelperRules.refusal(PowerSnapshot(percent: 80, onBattery: false, lowPower: false, thermal: .serious), onBatterySince: nil, now: now) != nil)
    #expect(LidHelperRules.refusal(PowerSnapshot(percent: 80, onBattery: false, lowPower: false, thermal: .critical), onBatterySince: nil, now: now) != nil)
}
