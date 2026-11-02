import Foundation
import IOKit.pwr_mgt
import Testing
@testable import REngine

/// The assertions this process holds with Rick's reason, as the system reports them.
private func held() -> Int {
    var all: Unmanaged<CFDictionary>?
    guard IOPMCopyAssertionsByProcess(&all) == kIOReturnSuccess, let table = all?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return 0 }
    return (table[NSNumber(value: getpid())] ?? []).filter { ($0["AssertName"] as? String)?.hasPrefix("Rick is keeping") == true }.count
}

@Suite(.serialized) struct StayAwakeTests {
    @Test func itHoldsOneAssertionUntilOff() throws {
        let awake = StayAwake()
        #expect(awake.since() == nil && held() == 0)
        let began = try awake.on(seconds: 60, now: Date(timeIntervalSince1970: 1_000))
        #expect(held() == 1 && awake.since(now: Date(timeIntervalSince1970: 1_001)) == began)
        let again = try awake.on(seconds: 60, now: Date(timeIntervalSince1970: 1_030))
        #expect(again == began && held() == 1, "asking again extends the one assertion and keeps the start")
        awake.off()
        #expect(held() == 0 && awake.since() == nil)
        awake.off()
    }

    @Test func theSystemDropsItAtTheDeadlineEvenIfNobodyAsks() async throws {
        let awake = StayAwake()
        try awake.on(seconds: 1)
        #expect(held() == 1)
        #expect(await waitUntil(.seconds(5)) { held() == 0 })
        #expect(awake.since() == nil)
    }

    @Test func itIsReleasedWhenTheOwnerGoesAway() throws {
        do { let awake = StayAwake(); try awake.on(seconds: 60); #expect(held() == 1) }
        #expect(held() == 0)
    }

    @Test func aNonsenseDurationIsRefused() {
        let awake = StayAwake()
        for seconds in [0, -5, StayAwake.longest + 1] { #expect(throws: EngineError.self) { try awake.on(seconds: seconds) } }
        #expect(held() == 0)
    }
}
