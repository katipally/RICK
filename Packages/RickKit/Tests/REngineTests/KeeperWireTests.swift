import Foundation
import Testing
import REngineWire

@Test func reasonsSurviveTheWire() throws {
    let until = Date(timeIntervalSince1970: 1_800_000_000)
    let reasons = [HoldReason(id: "task:1", kind: .task, label: "Sort the inbox", until: until), HoldReason(id: "manual", kind: .manual, label: "your keep awake", until: until)]
    for frame in [KeeperFrame.kPush(seq: 7, push: .reasons(reasons)), .kPush(seq: 8, push: .reasons([]))] {
        let line = try frame.line()
        #expect(line.last == 0x0A)
        #expect(try KeeperFrame.decode(line.dropLast()) == frame)
    }
}

@Test func aStatusCarriesItsReasonAndRelease() throws {
    let reason = HoldReason(id: "phone", kind: .phone, label: "your iPhone", until: Date(timeIntervalSince1970: 1_800_000_000))
    let always = HoldReason(id: "always_on", kind: .alwaysOn, label: "always on", until: .distantFuture)
    for status in [KeeperStatus(hold: .holding(since: Date(timeIntervalSince1970: 1_799_999_000)), reason: reason, lidAwake: true, batteryPercent: 64, onBattery: true),
                   KeeperStatus(hold: .holding(since: nil), reason: always, lidAwake: true),
                   KeeperStatus(hold: .released(.lidOnBattery)), KeeperStatus(hold: .released(.conflict))] {
        let frame = KeeperFrame.kCall(id: 1, call: .status(status))
        #expect(try KeeperFrame.decode(frame.line().dropLast()) == frame)
    }
}
