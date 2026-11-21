import Testing
@testable import RComputer

@Test func theDisplayAssertionIsTakenOnceAndReleasedOnEveryExit() {
    let awake = DisplayAwake()
    #expect(!awake.isHeld)
    awake.on(); awake.on()
    #expect(awake.isHeld)
    awake.off(); awake.off()
    #expect(!awake.isHeld, "released, and releasing again is harmless")
    func failing() throws { let held = DisplayAwake(); held.on(); defer { held.off() }; #expect(held.isHeld); throw CancellationError() }
    #expect(throws: CancellationError.self) { try failing() }
    awake.on()
    #expect(awake.isHeld, "it can be taken again after a release")
}
