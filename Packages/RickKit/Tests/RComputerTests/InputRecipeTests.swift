import CoreGraphics
import Foundation
import Testing
@testable import RComputer

@Test func theWindowLocationIsWindowLocalOnlyOnTheVersionItWasVerifiedOn() {
    #expect(!EventPoster.isWindowLocal(majorVersion: 26) && EventPoster.isWindowLocal(majorVersion: 27) && EventPoster.isWindowLocal(majorVersion: 28))
    let screen = CGPoint(x: 340, y: 520), origin = CGPoint(x: 100, y: 200)
    #expect(EventPoster.windowStamp(screen, origin: origin, windowLocal: true) == CGPoint(x: 240, y: 320))
    #expect(EventPoster.windowStamp(screen, origin: origin, windowLocal: false) == screen)
    #expect(EventPoster.windowStamp(screen, origin: nil, windowLocal: true) == screen)
}

@Test func eventsFallBackToThePublicPidPostWhenSkyLightSymbolsAreMissing() throws {
    let event = try #require(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left))
    let missing = SkyLightSymbols(handles: [])
    #expect(missing.postToPid == nil && missing.setAuthenticationMessage == nil)
    #expect(missing.post(event, to: pid_t.max, authenticated: true) == .publicAPI)
}

@Test func aRightButtonStepPostsRightMouseEvents() throws {
    let sink = RecordingSink()
    let poster = try EventPoster(sink: sink, skyLight: .system, pid: 5, window: 9, origin: .zero, windowLocal: true)
    for kind in [PointerStep.Kind.down, .up, .drag] { try poster.mouse(PointerStep(kind: kind, point: CGPoint(x: 10, y: 10), phase: 3, clickState: 1, button: 1)) }
    try poster.mouse(PointerStep(kind: .down, point: CGPoint(x: 10, y: 10), phase: 3, clickState: 1))
    #expect(sink.posted.map(\.type) == [.rightMouseDown, .rightMouseUp, .rightMouseDragged, .leftMouseDown])
}

@Test func menuEquivalentsMapOnlyCommandChordsOfOneCharacter() {
    #expect(MenuKeyEquivalent(key: "t", modifiers: ["cmd"]) == MenuKeyEquivalent(key: "T", modifiers: ["command"]))
    #expect(MenuKeyEquivalent(key: "z", modifiers: ["cmd", "shift"])?.modifiers == 1)
    #expect(MenuKeyEquivalent(key: "s", modifiers: ["cmd", "option", "ctrl"])?.modifiers == 6)
    #expect(MenuKeyEquivalent(key: "t", modifiers: ["shift"]) == nil)
    #expect(MenuKeyEquivalent(key: "return", modifiers: ["cmd"]) == nil)
    #expect(MenuKeyEquivalent(key: "t", modifiers: ["cmd", "fn"]) == nil)
    #expect(MenuKeyEquivalent(keys: ["cmd", "shift", "n"]) == MenuKeyEquivalent(key: "n", modifiers: ["cmd", "shift"]))
    #expect(MenuKeyEquivalent(keys: ["cmd"]) == nil)
}

@Test func aMenuItemMatchesOnCharacterModifiersAndEnabled() throws {
    let copy = try #require(MenuKeyEquivalent(key: "c", modifiers: ["cmd"]))
    #expect(copy.matches(cmdChar: "C", cmdModifiers: 0, enabled: true) && copy.matches(cmdChar: "c", cmdModifiers: nil, enabled: true))
    #expect(!copy.matches(cmdChar: "C", cmdModifiers: 1, enabled: true) && !copy.matches(cmdChar: "C", cmdModifiers: 0, enabled: false) && !copy.matches(cmdChar: nil, cmdModifiers: 0, enabled: true))
}

@Test func theMenuBarIsSearchedForTheEnabledItemWithTheEquivalent() throws {
    func item(_ title: String, _ char: String, _ modifiers: Int, enabled: Bool = true, _ kids: [FakeComputerElement] = []) -> FakeComputerElement {
        let element = FakeComputerElement("AXMenuItem", title, enabled: enabled, kids)
        element.setAttribute("AXMenuItemCmdChar", char)
        element.setAttribute("AXMenuItemCmdModifiers", String(modifiers))
        return element
    }
    let disabled = item("Close Tab", "T", 1, enabled: false)
    let reopen = item("Reopen Closed Tab", "T", 1)
    let sub = FakeComputerElement("AXMenuItem", "History", [FakeComputerElement("AXMenu", "", [reopen])])
    let bar = FakeComputerElement("AXMenuBar", "", [
        FakeComputerElement("AXMenuBarItem", "File", [FakeComputerElement("AXMenu", "", [item("New Tab", "T", 0), disabled])]),
        FakeComputerElement("AXMenuBarItem", "Go", [FakeComputerElement("AXMenu", "", [sub])])])
    let found = try #require(MenuKeyEquivalent(key: "t", modifiers: ["cmd", "shift"])?.find(in: bar))
    #expect(found.node().title == "Reopen Closed Tab")
    #expect(MenuKeyEquivalent(key: "q", modifiers: ["cmd"])?.find(in: bar) == nil)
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

private final class FrontScript: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [pid_t?]
    private var restored: [pid_t] = []
    init(_ queue: [pid_t?]) { self.queue = queue }
    func next() -> pid_t? { lock.withLock { queue.count > 1 ? queue.removeFirst() : queue.first ?? nil } }
    func restore(_ pid: pid_t) { lock.withLock { restored.append(pid) } }
    var restoredPIDs: [pid_t] { lock.withLock { restored } }
}

@Test func anActThatPulledTheTargetForwardGivesTheFrontBackOnce() async {
    #expect(FrontWatch.moved(from: 1, to: 2, target: 2) && !FrontWatch.moved(from: 2, to: 2, target: 2) && !FrontWatch.moved(from: nil, to: 2, target: 2) && !FrontWatch.moved(from: 1, to: 3, target: 2))
    let script = FrontScript([1, 2])
    let watch = FrontWatch(target: 2, front: script.next, watch: UndoWatch(epoch: { 0 }, userSwitched: { false }), restore: script.restore)
    #expect(await watch.finish())
    #expect(script.restoredPIDs == [1])
}

@Test func aSwitchTheUserMadeIsLeftAlone() async {
    let script = FrontScript([1, 2])
    let watch = FrontWatch(target: 2, front: script.next, watch: UndoWatch(epoch: { 0 }, userSwitched: { true }), restore: script.restore)
    #expect(await !watch.finish())
    #expect(script.restoredPIDs.isEmpty)
}
