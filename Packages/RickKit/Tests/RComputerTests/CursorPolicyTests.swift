import AppKit
import Testing
@testable import RComputer

private func line(_ times: [TimeInterval], to x: CGFloat = 300) -> MotionPlan {
    let last = times.last ?? 1
    return MotionPlan(duration: last, arrival: last, samples: times.map { ($0, CGPoint(x: x * CGFloat($0 / last), y: 0)) })
}

private final class FakeClock: @unchecked Sendable {
    var now: TimeInterval = 100
}

@Test func theCursorWindowFlipsQuartzPointsAcrossDisplaysOfDifferentHeights() {
    let tip = CGPoint(x: 10, y: 20)
    // AppKit frames. The secondary sits right of the primary, taller, and hangs below it; the third is above.
    let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let tall = CGRect(x: 1440, y: -240, width: 2560, height: 1440)
    let above = CGRect(x: 0, y: 900, width: 1920, height: 1200)
    let screens = [primary, tall, above]
    // Quartz: y down from the primary's top, so the same displays are (0,0,1440,900), (1440,-300,2560,1440) and (0,-1200,1920,1200).
    let cases: [(quartz: CGPoint, cocoa: CGPoint)] = [
        (CGPoint(x: 100, y: 100), CGPoint(x: 100, y: 800)),
        (CGPoint(x: 2000, y: 1100), CGPoint(x: 2000, y: -200)),
        (CGPoint(x: 2000, y: -250), CGPoint(x: 2000, y: 1150)),
        (CGPoint(x: 100, y: -100), CGPoint(x: 100, y: 1000))
    ]
    for item in cases {
        #expect(screens.contains { $0.contains(item.cocoa) })
        let origin = OverlayGeometry.windowOrigin(forTip: item.quartz, tipInWindow: tip, screens: screens)
        #expect(origin == CGPoint(x: item.cocoa.x - tip.x, y: item.cocoa.y - tip.y))
    }
    #expect(OverlayGeometry.windowOrigin(forTip: .zero, tipInWindow: tip, screens: []) == nil)
}

@Test func theCursorWindowStaysOnADisplayWhenTheTipLeavesEveryOne() {
    let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let origin = OverlayGeometry.windowOrigin(forTip: CGPoint(x: -50, y: 450), tipInWindow: .zero, screens: [primary])
    #expect(origin == CGPoint(x: 0, y: 450))
}

@Test func theCursorStacksDirectlyAboveItsTargetAtTheTargetsOwnLevel() {
    let windows = [StackEntry(id: 9, layer: 0), StackEntry(id: 7, layer: 0), StackEntry(id: 5, layer: 0)]
    #expect(CursorStacking.decide(realPointer: false, target: 7, windows: windows) == .above(window: 7, level: 0, raise: false),
            "a window in front of the target stays in front of the cursor")
    #expect(CursorStacking.decide(realPointer: false, target: 9, windows: windows) == .above(window: 9, level: 0, raise: true))
    let palette = [StackEntry(id: 3, layer: 3), StackEntry(id: 7, layer: 0)]
    #expect(CursorStacking.decide(realPointer: false, target: 7, windows: palette) == .above(window: 7, level: 0, raise: true),
            "a floating palette is another level, so it does not count as in front")
    #expect(CursorStacking.decide(realPointer: false, target: 3, windows: palette) == .above(window: 3, level: 3, raise: true))
}

@Test func theCursorFloatsForTheRealPointerAndForATargetItCannotFind() {
    let windows = [StackEntry(id: 7, layer: 0)]
    #expect(CursorStacking.decide(realPointer: true, target: 7, windows: windows) == .floating)
    #expect(CursorStacking.decide(realPointer: false, target: nil, windows: windows) == .floating)
}

@Test func theCursorIsHiddenForATargetThatIsGoneOrCoveredAtTheCursorsPoint() {
    let covering = StackEntry(id: 9, layer: 0, bounds: CGRect(x: 0, y: 0, width: 100, height: 100))
    let target = StackEntry(id: 7, layer: 0, bounds: CGRect(x: 0, y: 0, width: 500, height: 500))
    #expect(CursorStacking.decide(realPointer: false, target: 8, windows: [target]) == .hidden, "a closed or off-screen window")
    #expect(CursorStacking.decide(realPointer: false, target: 7, windows: []) == .hidden)
    #expect(CursorStacking.decide(realPointer: false, target: 7, windows: [covering, target], point: CGPoint(x: 50, y: 50)) == .hidden)
    #expect(CursorStacking.decide(realPointer: false, target: 7, windows: [covering, target], point: CGPoint(x: 300, y: 300)) == .above(window: 7, level: 0, raise: false),
            "uncovered, the cursor sits just above the target and never above the window in front")
    #expect(CursorStacking.decide(realPointer: true, target: 7, windows: [covering, target], point: CGPoint(x: 50, y: 50)) == .floating)
    let bar = StackEntry(id: 2, layer: 24, bounds: CGRect(x: 0, y: 0, width: 2000, height: 2000))
    #expect(CursorStacking.decide(realPointer: false, target: 7, windows: [bar, target], point: CGPoint(x: 50, y: 50)) == .above(window: 7, level: 0, raise: true),
            "a window at another level never counts as covering")
}

@Test func reduceMotionKeepsOnlyAShortFade() {
    let full = CursorEffects.policy(reduceMotion: false)
    #expect(full.trail && full.squish && full.float && full.ripple)
    let reduced = CursorEffects.policy(reduceMotion: true)
    #expect(!reduced.trail && !reduced.squish && !reduced.float && !reduced.ripple)
    #expect(reduced.fadeIn > 0 && reduced.fadeOut > 0 && reduced.fadeOut < full.fadeOut)
}

@Test func theChipNamesRickOnlyForRealInputAndTypingWinsOverIt() {
    #expect(CursorChip.shown(realInput: false, typing: false) == nil)
    #expect(CursorChip.shown(realInput: true, typing: false) == .rick)
    #expect(CursorChip.shown(realInput: false, typing: true) == .typing)
    #expect(CursorChip.shown(realInput: true, typing: true) == .typing)
}

@Test @MainActor func theSurfaceHoldsTheTipTheChipAndAllTheEffectsAroundTheTip() {
    for chip in [CGSize(width: 20, height: 10), AgentCursorView.chipSize, CGSize(width: 140, height: 30)] {
        let (size, tip) = CursorSurface.layout(chip: chip)
        let bounds = CGRect(origin: .zero, size: size)
        let box = CGRect(origin: CursorSurface.chipOrigin(tip: tip, chip: chip), size: chip)
        #expect(bounds.contains(box))
        #expect(bounds.contains(CGRect(x: tip.x - CursorSurface.reach, y: tip.y - CursorSurface.reach, width: 2 * CursorSurface.reach, height: 2 * CursorSurface.reach)))
        #expect(box.minX > tip.x && box.maxY < tip.y, "the chip hangs right of and below the tip")
    }
    let (size, _) = AgentCursorView.surface
    #expect(size.width * size.height < 104 * 80)
}

@Test func theTailKeepsOnlyTheLastFractionOfASecondAndNeverStreaksFar() {
    let history: [(t: TimeInterval, point: CGPoint)] = (0...10).map { (Double($0) * 0.04, CGPoint(x: Double($0) * 3, y: 0)) }
    let offsets = MotionTail.offsets(history, now: 0.4)
    #expect(offsets.first == .zero)
    #expect(offsets.count == 5, "samples at 0.4, 0.36 ... 0.24 are within 0.18 s")
    #expect(offsets.last == CGPoint(x: -12, y: 0))
    let far: [(t: TimeInterval, point: CGPoint)] = [(0.9, CGPoint(x: 0, y: 0)), (1.0, CGPoint(x: 400, y: 300))]
    let cut = MotionTail.offsets(far, now: 1.0)
    #expect(cut.count == 2 && abs(hypot(cut[1].x, cut[1].y) - MotionTail.maxLength) < 0.001, "cut at the longest tail, on the path")
    #expect(cut[1].x < 0 && cut[1].y < 0, "behind the tip")
    #expect(MotionTail.offsets([], now: 1).isEmpty)
    #expect(MotionTail.offsets([(0, CGPoint(x: 5, y: 5))], now: 1) == [.zero])
}

@Test @MainActor func theTailRibbonTapersFromTheTipAndFlipsToLayerSpace() throws {
    let offsets = [CGPoint.zero, CGPoint(x: -10, y: 0), CGPoint(x: -20, y: -10)]
    let path = try #require(AgentCursorView.ribbon(offsets, width: 6))
    let box = path.boundingBox
    #expect(box.minX < -19 && box.maxX <= 3.01 && box.maxY > 9, "moving up-left on screen is up in layer space")
    #expect(AgentCursorView.ribbon([.zero], width: 6) == nil)
}

@Test @MainActor func aPlanIsFollowedByTheClockNotByCountingFrames() {
    let clock = FakeClock()
    let player = MotionPlayer(clock: { clock.now })
    var seen: [CGPoint] = []
    var finished = 0
    player.start(line([0, 0.1, 0.2, 0.3]), frame: { point, _ in seen.append(point) }, finished: { finished += 1 })
    #expect(seen == [CGPoint(x: 0, y: 0)] && player.isPlaying, "the first point shows at once")
    player.tick(100.15)
    #expect(abs(seen.last!.x - 150) < 0.001, "halfway through the plan, interpolated between samples")
    player.tick(100.2)
    #expect(abs(seen.last!.x - 200) < 0.001)
    #expect(player.isPlaying && finished == 0)
    player.tick(100.9)
    #expect(seen.last == CGPoint(x: 300, y: 0), "a late frame skips ahead and lands on the end")
    #expect(!player.isPlaying && finished == 1)
    player.tick(101)
    #expect(finished == 1 && seen.count == 4, "a finished run shows nothing more")
}

@Test @MainActor func aRetimedPlanFinishesOnItsShorterClock() {
    let clock = FakeClock()
    let player = MotionPlayer(clock: { clock.now })
    var last = CGPoint.zero
    player.start(line([0, 0.2, 0.4, 0.6, 0.8]).retimed(to: 0.2), frame: { point, _ in last = point }, finished: {})
    player.tick(100.1)
    #expect(abs(last.x - 150) < 0.001)
    player.tick(100.2)
    #expect(last == CGPoint(x: 300, y: 0) && !player.isPlaying)
}

@Test @MainActor func startingAPlanFinishesTheOneBeforeIt() {
    let player = MotionPlayer(clock: { 0 })
    var finished: [String] = []
    player.start(line([0, 1]), frame: { _, _ in }, finished: { finished.append("first") })
    player.start(line([0, 1]), frame: { _, _ in }, finished: { finished.append("second") })
    #expect(finished == ["first"])
    player.stop()
    #expect(finished == ["first", "second"] && !player.isPlaying)
}

@Test @MainActor func playReturnsOnArrivalAndWhenCancelled() async {
    let clock = FakeClock()
    let player = MotionPlayer(clock: { clock.now })
    let arrives = Task { @MainActor in await player.play(line([0, 0.3])) { _, _ in } }
    while !player.isPlaying { await Task.yield() }
    player.tick(100.31)
    await arrives.value
    #expect(!player.isPlaying)
    let cancelled = Task { @MainActor in await player.play(line([0, 30])) { _, _ in } }
    while !player.isPlaying { await Task.yield() }
    cancelled.cancel()
    await cancelled.value
    #expect(!player.isPlaying)
}

/// A sleep the test ends by hand, one gate per call, that does not notice cancellation: the worst case for a watchdog that outlives its run.
private actor Gates {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    var count: Int { waiting.count }
    func sleep() async { await withCheckedContinuation { waiting.append($0) } }
    func release(_ index: Int) { waiting[index].resume() }
}

@MainActor private func waitForGates(_ gates: Gates, _ count: Int) async {
    while await gates.count < count { await Task.yield() }
}

@Test @MainActor func aWatchdogOfAnEarlierRunNeverEndsTheRunThatFollowsIt() async {
    let clock = FakeClock()
    let gates = Gates()
    let player = MotionPlayer(clock: { clock.now }, sleep: { _ in await gates.sleep() })
    let first = Task { @MainActor in await player.play(line([0, 0.3])) { _, _ in } }
    await waitForGates(gates, 1)
    player.tick(100.31)
    await first.value
    let second = Task { @MainActor in await player.play(line([0, 30])) { _, _ in } }
    await waitForGates(gates, 2)
    #expect(player.isPlaying)
    await gates.release(0)
    for _ in 0..<20 { await Task.yield() }
    #expect(player.isPlaying, "the first run's watchdog fires late and leaves the second run alone")
    await gates.release(1)
    await second.value
    #expect(!player.isPlaying, "a run whose frames never come is ended by its own watchdog")
}

@Test @MainActor func aCancelledRunsWatchdogDoesNotEndTheNextRun() async {
    let clock = FakeClock()
    let gates = Gates()
    let player = MotionPlayer(clock: { clock.now }, sleep: { _ in await gates.sleep() })
    let first = Task { @MainActor in await player.play(line([0, 30])) { _, _ in } }
    await waitForGates(gates, 1)
    first.cancel()
    await first.value
    let second = Task { @MainActor in await player.play(line([0, 30])) { _, _ in } }
    await waitForGates(gates, 2)
    await gates.release(0)
    for _ in 0..<20 { await Task.yield() }
    #expect(player.isPlaying)
    second.cancel()
    await second.value
    await gates.release(1)
}

@Test func aBackgroundMoveIsSqueezedToTheBudgetAndAShortOneIsLeftAlone() {
    let long = line([0, 0.2, 0.4, 0.7])
    let squeezed = long.capped(at: MotionPlan.backgroundBudget)
    #expect(abs(squeezed.arrival - MotionPlan.backgroundBudget) < 1e-9 && squeezed.start == long.start && squeezed.end == long.end)
    #expect(abs(squeezed.samples[1].t - 0.2 * 0.3 / 0.7) < 1e-9)
    let short = line([0, 0.1, 0.2])
    #expect(short.capped(at: MotionPlan.backgroundBudget).arrival == 0.2)
    #expect(MotionPlan.backgroundBudget <= 0.3)
}

@Test func theGlowIsStrongerOnDark() {
    #expect(CursorLook.glowOpacity.dark > CursorLook.glowOpacity.light)
}

@Test @MainActor func theStatusHintTellsTheTruthAboutTakingOver() {
    let status = ComputerUseStatus()
    #expect(status.hint == nil && status.line(after: "Working") == "Working", "no app in use, nothing to add")
    status.start(app: "Safari")
    status.input(real: false, keyboard: true)
    let background = status.hint
    status.input(real: false, keyboard: false)
    #expect(background == status.hint, "nothing of the user's is used in the background")
    #expect(background?.contains("pause") == false)
    status.input(real: true, keyboard: false)
    #expect(status.hint?.contains("mouse") == true && status.hint?.contains("key") == false)
    status.input(real: true, keyboard: true)
    #expect(status.hint?.contains("mouse") == true && status.hint?.contains("key") == true)
    status.end()
    #expect(status.app == nil && status.hint == nil && !status.realInput)
}

@Test @MainActor func theStatusLineNamesTheAppOnceAndEndsWithTheHint() {
    let status = ComputerUseStatus()
    status.start(app: "Safari")
    status.input(real: true, keyboard: false)
    #expect(status.line(after: "Typing in Safari") == "Typing in Safari · Move the mouse to pause")
    #expect(status.line(after: "Using your Mac") == "Using your Mac: Safari · Move the mouse to pause")
}

@Test @MainActor func theCursorViewIsAVectorArrowWhoseTipIsItsHotspotAndWhoseLayersFollowTheScreenScale() throws {
    let box = AgentCursorView.arrowPath.boundingBox
    #expect(box.maxX > 0 && box.maxY == 0 && box.minX == 0 && box.height < 24, "tip at the origin, the body below and to the right")
    let size = AgentCursorView.surface.size
    let view = AgentCursorView(frame: NSRect(origin: .zero, size: size))
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
    window.contentView = view
    func scales(_ layer: CALayer) -> [CGFloat] { [layer.contentsScale] + (layer.sublayers ?? []).flatMap(scales) }
    let root = try #require(view.layer)
    #expect(scales(root).allSatisfy { $0 == window.backingScaleFactor })
    view.click(.policy(reduceMotion: false))
    #expect(scales(root).allSatisfy { $0 == window.backingScaleFactor }, "the ripple is made at the same scale")
    let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: bitmap)
    #expect(bitmap.representation(using: .png, properties: [:]).map { $0.count > 200 } == true)
}

@Test @MainActor func theViewShowsAndClearsTheChipWithoutResizingTheSurface() {
    let view = AgentCursorView(frame: NSRect(origin: .zero, size: AgentCursorView.surface.size))
    for kind in [CursorChip.rick, .typing, nil] { view.setChip(kind, effects: .policy(reduceMotion: kind == .typing)) }
    view.setTail([.zero, CGPoint(x: -8, y: 0)])
    view.setTail([])
    view.setFloating(true)
    view.setFloating(false)
    #expect(view.frame.size == AgentCursorView.surface.size)
}

@Test @MainActor func theOverlayReportsTheAppAndWhoseInputToTheStatusAndClearsItOnHide() {
    let status = ComputerUseStatus()
    let overlay = DesktopOverlay(status: status)
    overlay.show(app: "Safari")
    #expect(status.app == "Safari" && !status.realInput)
    overlay.begin(.realInput)
    #expect(status.realInput)
    overlay.end(.realInput)
    #expect(status.app == "Safari")
    overlay.hide()
    #expect(status.app == nil && !status.realInput)
}
