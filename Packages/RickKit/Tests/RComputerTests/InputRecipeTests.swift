import CoreGraphics
import Foundation
import Testing
@testable import RComputer

@Test func aRightButtonStepPostsRightMouseEvents() throws {
    let host = FakeRealHost()
    let poster = try EventPoster(real: host, pointer: true)
    for kind in [PointerStep.Kind.down, .up, .drag] { try poster.mouse(PointerStep(kind: kind, point: CGPoint(x: 10, y: 10), clickState: 1, button: 1)) }
    try poster.mouse(PointerStep(kind: .down, point: CGPoint(x: 10, y: 10), clickState: 1))
    #expect(host.posted.map(\.type) == [.rightMouseDown, .rightMouseUp, .rightMouseDragged, .leftMouseDown])
}

@Test func lazyWebAppsAreRecognisedByTheFrameworksTheyShip() {
    #expect(SystemComputerBackend.hasLazyWebAccessibility(frameworks: ["Electron Framework.framework", "Squirrel.framework"]))
    #expect(SystemComputerBackend.hasLazyWebAccessibility(frameworks: ["Google Chrome Framework.framework"]))
    #expect(SystemComputerBackend.hasLazyWebAccessibility(frameworks: ["Chromium Embedded Framework.framework"]))
    #expect(SystemComputerBackend.hasLazyWebAccessibility(frameworks: ["libcef.dylib"]))
    #expect(!SystemComputerBackend.hasLazyWebAccessibility(frameworks: ["Sparkle.framework", "WebKit.framework"]) && !SystemComputerBackend.hasLazyWebAccessibility(frameworks: []))
}

@Test func aWebWaitIsCachedPerProcessLifetimeAndRetriedAfterABackoffAtMostThreeTimes() {
    let now = ContinuousClock.now
    let stamp = WebEnablement.Stamp(seconds: 10, microseconds: 5)
    #expect(WebEnablement.next(cached: nil, observed: stamp, now: now) == .run(priorTimeouts: 0))
    let done = WebEnablement(stamp: stamp, wait: .complete)
    #expect(WebEnablement.next(cached: done, observed: stamp, now: now + .seconds(3600)) == .skip(complete: true))
    #expect(WebEnablement.next(cached: done, observed: WebEnablement.Stamp(seconds: 11, microseconds: 5), now: now) == .run(priorTimeouts: 0))
    #expect(WebEnablement.next(cached: done, observed: nil, now: now) == .run(priorTimeouts: 0))
    let timedOut = WebEnablement(stamp: stamp, wait: .timedOut(attempts: 1, at: now))
    #expect(WebEnablement.next(cached: timedOut, observed: stamp, now: now + .seconds(1)) == .skip(complete: false))
    #expect(WebEnablement.next(cached: timedOut, observed: stamp, now: now + WebEnablement.retryBackoff) == .run(priorTimeouts: 1))
    let spent = WebEnablement(stamp: stamp, wait: .timedOut(attempts: WebEnablement.maxAttempts, at: now))
    #expect(WebEnablement.next(cached: spent, observed: stamp, now: now + .seconds(3600)) == .skip(complete: false))
}

@Test func theCurrentProcessHasAStartStampAndADeadOneHasNone() {
    let own = WebEnablement.startStamp(pid: ProcessInfo.processInfo.processIdentifier)
    #expect(own != nil && own == WebEnablement.startStamp(pid: ProcessInfo.processInfo.processIdentifier))
    #expect(WebEnablement.startStamp(pid: 0x7FFF_FFF0) == nil)
}

private final class FakeOcclusion: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    var calls: [String] { lock.withLock { log } }
    func set(_ window: UInt32, _ on: Bool) -> Bool? { lock.withLock { log.append("\(window):\(on)") }; return true }
}

@Test func occlusionKeepAlivePinsOnlyUnoccludedWindowsAndRestoresThemOnRelease() {
    let fake = FakeOcclusion()
    let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
    let keep = OcclusionKeepAlive(enabled: { true }, set: fake.set, candidates: { _ in [
        .init(id: 1, bounds: bounds, covering: []),
        .init(id: 2, bounds: bounds, covering: [bounds]),
        .init(id: 3, bounds: bounds, covering: [CGRect(x: 0, y: 0, width: 200, height: 300)])] })
    #expect(keep.keepVisible(pid: 9) == 2 && keep.keepVisible(pid: 9) == 0)
    #expect(fake.calls == ["1:false", "3:false"])
    keep.releaseAll(); keep.releaseAll()
    #expect(fake.calls == ["1:false", "3:false", "1:true", "3:true"] || fake.calls == ["1:false", "3:false", "3:true", "1:true"])
}

@Test func occlusionKeepAliveDoesNothingWhenSwitchedOffOrOnAnotherOS() {
    let fake = FakeOcclusion()
    let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
    let off = OcclusionKeepAlive(enabled: { false }, set: fake.set, candidates: { _ in [.init(id: 1, bounds: bounds, covering: [])] })
    #expect(off.keepVisible(pid: 9) == 0 && fake.calls.isEmpty)
    #expect(OcclusionKeepAlive.isSupported(majorVersion: 27) && !OcclusionKeepAlive.isSupported(majorVersion: 26) && !OcclusionKeepAlive.isSupported(majorVersion: 28))
    #expect(!OcclusionKeepAlive.looksUnoccluded(bounds: .zero, covering: []))
}
