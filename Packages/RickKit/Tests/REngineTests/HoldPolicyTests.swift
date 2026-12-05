import Foundation
import Testing
import REngineWire

private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
private let task = HoldReason(id: "task:1", kind: .task, label: "Sort the inbox", until: now.addingTimeInterval(600))
private let phone = HoldReason(id: "phone", kind: .phone, label: "your iPhone", until: now.addingTimeInterval(900))

private func decide(percent: Int? = 80, onBattery: Bool = false, thermal: ProcessInfo.ThermalState = .nominal, reasons: [HoldReason] = [task], lidClosed: Bool = false,
                    externalDisplay: Bool = false, lidAllowed: Bool = true, holding: Bool = true, lidOnBatterySince: Date? = nil, heldSince: Date? = nil) -> HoldPolicy.Decision {
    HoldPolicy.decide(percent: percent, onBattery: onBattery, thermal: thermal, reasons: reasons, lidClosed: lidClosed, externalDisplay: externalDisplay, lidAllowed: lidAllowed,
                      now: now, holding: holding, lidOnBatterySince: lidOnBatterySince, heldSince: heldSince)
}

@Test func withNoLiveReasonNothingIsHeld() {
    #expect(decide(reasons: []) == .release(.idle))
    #expect(decide(reasons: [HoldReason(id: "old", kind: .manual, label: "", until: now)]) == .release(.idle))
    #expect(decide(reasons: [], lidClosed: true) == .release(.idle))
}

@Test func theLongestLiveReasonIsTheOneShown() {
    #expect(decide(reasons: [task, phone]) == .holdOpen(phone))
    #expect(decide(reasons: [task, phone], lidClosed: true) == .holdLid(phone))
}

@Test func batteryLetsGoAtThirtyAndComesBackAtThirtyFive() {
    #expect(decide(percent: 31, onBattery: true, holding: true) == .holdOpen(task))
    #expect(decide(percent: 30, onBattery: true, holding: true) == .release(.battery))
    #expect(decide(percent: 34, onBattery: true, holding: false) == .release(.battery))
    #expect(decide(percent: 35, onBattery: true, holding: false) == .holdOpen(task))
    #expect(decide(percent: 10, onBattery: false) == .holdOpen(task))
    #expect(decide(percent: nil, onBattery: true) == .holdOpen(task))
}

@Test func heatDropsAClosedLidAndCriticalHeatDropsEverything() {
    #expect(decide(thermal: .serious) == .holdOpen(task))
    #expect(decide(thermal: .serious, lidClosed: true) == .release(.thermal))
    #expect(decide(thermal: .critical) == .release(.critical))
    #expect(decide(thermal: .critical, lidClosed: true) == .release(.critical))
}

@Test func lowPowerModeIsNotACutoff() {
    // PowerSnapshot.lowPower is not an input, so nothing about Low Power Mode can release; on battery above the floor it holds.
    #expect(decide(percent: 50, onBattery: true) == .holdOpen(task))
}

@Test func aClosedLidOnBatteryHoldsOnlyForATaskAndAtMostThirtyMinutes() {
    #expect(decide(onBattery: true, reasons: [phone], lidClosed: true, lidOnBatterySince: now) == .release(.lidOnBattery))
    #expect(decide(onBattery: true, reasons: [task, phone], lidClosed: true, lidOnBatterySince: now) == .holdLid(task))
    #expect(decide(onBattery: true, lidClosed: true, lidOnBatterySince: now.addingTimeInterval(-1_799)) == .holdLid(task))
    #expect(decide(onBattery: true, lidClosed: true, lidOnBatterySince: now.addingTimeInterval(-HoldPolicy.lidBatteryCap)) == .release(.lidOnBattery))
    #expect(decide(onBattery: false, reasons: [phone], lidClosed: true, lidOnBatterySince: now.addingTimeInterval(-7_200)) == .holdLid(phone))
}

@Test func aClosedLidWithAnExternalDisplayCountsAsOpen() {
    #expect(decide(onBattery: true, reasons: [phone], lidClosed: true, externalDisplay: true) == .holdOpen(phone))
    #expect(decide(thermal: .serious, lidClosed: true, externalDisplay: true) == .holdOpen(task))
}

@Test func aClosedLidSleepsWhenTheOwnerTurnedItOff() {
    #expect(decide(lidClosed: true, lidAllowed: false) == .release(.idle))
    #expect(decide(lidClosed: false, lidAllowed: false) == .holdOpen(task))
}

@Test func noHoldOutlastsTheOneDayCeiling() {
    #expect(decide(heldSince: now.addingTimeInterval(-86_399)) == .holdOpen(task))
    #expect(decide(heldSince: now.addingTimeInterval(-HoldPolicy.ceiling)) == .release(.ceiling))
    #expect(decide(lidClosed: true, heldSince: now.addingTimeInterval(-HoldPolicy.ceiling)) == .release(.ceiling))
}

private let always = HoldReason(id: "always_on", kind: .alwaysOn, label: "always on", until: .distantFuture)

@Test func alwaysOnOnPowerHoldsAClosedLidWithNoLimit() {
    let since = HoldPolicy.heldSince(now.addingTimeInterval(-7 * 86_400), now: now, reasons: [always], onBattery: false)
    #expect(since == nil)
    #expect(decide(reasons: [always], lidClosed: true, heldSince: since) == .holdLid(always))
    #expect(decide(reasons: [always, task], lidClosed: true, heldSince: since) == .holdLid(always))
    #expect(decide(reasons: [always], heldSince: since) == .holdOpen(always))
}

@Test func alwaysOnStillHonorsHeatAndTheBatteryLimits() {
    #expect(decide(percent: 30, onBattery: true, reasons: [always]) == .release(.battery))
    #expect(decide(percent: 80, onBattery: true, reasons: [always]) == .holdOpen(always))
    #expect(decide(percent: 80, onBattery: true, reasons: [always], lidClosed: true, lidOnBatterySince: now) == .release(.lidOnBattery))
    #expect(decide(percent: 80, onBattery: true, reasons: [always, task], lidClosed: true, lidOnBatterySince: now) == .holdLid(task))
    #expect(decide(thermal: .serious, reasons: [always], lidClosed: true) == .release(.thermal))
    #expect(decide(thermal: .critical, reasons: [always]) == .release(.critical))
}

@Test func theDayLimitCountsFromTheChargerComingOutForAlwaysOn() {
    #expect(HoldPolicy.heldSince(nil, now: now, reasons: [always], onBattery: true) == now)
    let unplugged = now.addingTimeInterval(-3_600)
    #expect(HoldPolicy.heldSince(unplugged, now: now, reasons: [always], onBattery: true) == unplugged)
    #expect(decide(onBattery: true, reasons: [always], heldSince: now.addingTimeInterval(-HoldPolicy.ceiling)) == .release(.ceiling))
}

@Test func withoutAlwaysOnTheClockIsAsBefore() {
    #expect(HoldPolicy.heldSince(nil, now: now, reasons: [task], onBattery: false) == now)
    #expect(HoldPolicy.heldSince(nil, now: now, reasons: [task, phone], onBattery: true) == now)
    #expect(HoldPolicy.heldSince(now.addingTimeInterval(-60), now: now, reasons: [task], onBattery: false) == now.addingTimeInterval(-60))
    #expect(HoldPolicy.heldSince(now, now: now, reasons: [], onBattery: false) == nil)
    #expect(decide(lidClosed: true, heldSince: now.addingTimeInterval(-HoldPolicy.ceiling)) == .release(.ceiling))
}
