import ApplicationServices
import Foundation
import RCore
import RChat
import Testing
@testable import RComputer

@MainActor
@Suite struct ShowTellTests {
    private final class Log {
        var drawn: [BoardItem] = [], glides: [CGPoint] = [], erased = 0, searched: [String] = []
    }

    private let region = CGRect(x: 100, y: 50, width: 800, height: 600)
    private let screens = [CGRect(x: 0, y: 0, width: 1_440, height: 900), CGRect(x: 1_440, y: -200, width: 2_560, height: 1_440)]

    private func rig(found: [String: CGRect] = [:], armed: Bool = true, root: FakeAXNode? = nil) -> (tell: ShowTell, log: Log) {
        let log = Log()
        let tell = ShowTell(find: { label in log.searched.append(label); return found[label] }, glide: { log.glides.append($0) }, draw: { log.drawn += $0 }, erase: { log.erased += 1 }, displays: { screens }, walking: { false })
        if armed {
            let size = CGSize(width: 1_600, height: 1_200)
            let frame = GlanceFrame(jpeg: Data(), region: region, pixelSize: size, pid: 1)
            let tree = root ?? FakeAXNode(kAXWindowRole, frame: region, [fakeButton("Export", CGRect(x: 200, y: 100, width: 80, height: 30)), fakeButton("Back", CGRect(x: 120, y: 100, width: 40, height: 30))])
            tell.arm(frame, controls: ControlsMap.build(root: tree, region: region, pixelSize: size, budget: WalkBudget(seconds: 5, maxNodes: 100)))
        }
        return (tell, log)
    }

    private let export = CGRect(x: 200, y: 100, width: 80, height: 30)

    @Test func aControlCueMovesTheCursorAndBoxesTheControl() async {
        let (tell, log) = rig()
        let outcome = await tell.place(ReplyCue(action: .point, target: .control(2), note: "here", at: 0)).outcome
        #expect(outcome == .drawn(frame: export, grounded: true))
        #expect(log.glides == [CGPoint(x: export.midX, y: export.midY)])
        #expect(log.drawn.count == 1 && log.drawn[0].kind == .box && log.drawn[0].anchor.followed?.frame == export && log.drawn[0].text == "here")
        #expect(log.drawn[0].id.hasPrefix(ShowTell.inkPrefix))
    }

    @Test func aMovedControlIsPlacedWhereItIsNow() async {
        let element = fakeButton("Export", export)
        let (tell, log) = rig(root: FakeAXNode(kAXWindowRole, frame: region, [element]))
        let now = CGRect(x: 400, y: 300, width: 80, height: 30)
        element.info.frame = now
        #expect(await tell.place(ReplyCue(action: .point, target: .control(1), at: 0)).outcome == .drawn(frame: now, grounded: true))
        element.info.frame = nil
        #expect(await tell.place(ReplyCue(action: .point, target: .control(1), at: 0)).outcome == .drawn(frame: export, grounded: true))
        #expect(log.drawn.count == 2)
        #expect(log.drawn[0].anchor.followed?.frame == now)
        #expect(log.drawn[1].anchor == .rect(export), "A control the app cannot be asked about is not followed")
    }

    @Test func aControlCueAndAPixelSnappedToItFollowItsElementAndOtherTargetsDoNot() async {
        let element = fakeButton("Export", export)
        let (tell, log) = rig(found: ["Save": CGRect(x: 1_500, y: 40, width: 60, height: 20)], root: FakeAXNode(kAXWindowRole, frame: region, [element]))
        _ = await tell.place(ReplyCue(action: .point, target: .control(1), at: 0)).outcome
        _ = await tell.place(ReplyCue(action: .point, target: .text("Save"), at: 0)).outcome
        _ = await tell.place(ReplyCue(action: .point, target: .pixel(x: 280, y: 130, display: nil), at: 0)).outcome
        _ = await tell.place(ReplyCue(action: .point, target: .pixel(x: 1_200, y: 1_000, display: nil), at: 0)).outcome
        #expect(log.drawn.map { $0.anchor.followed != nil } == [true, false, true, false])
        let moved = CGRect(x: 420, y: 310, width: 80, height: 30)
        element.info.frame = moved
        #expect(await log.drawn[0].anchor.followed?.locate() == moved)
        #expect(await log.drawn[2].anchor.followed?.locate() == moved)
        element.info.frame = nil
        #expect(await log.drawn[0].anchor.followed?.locate() == nil)
    }

    @Test func aMissingControlOrNoArmedPictureIsReportedAndNothingIsDrawn() async {
        let (tell, log) = rig()
        #expect(await tell.place(ReplyCue(action: .point, target: .control(9), at: 0)).outcome == .unresolved(.control(9)))
        let bare = rig(armed: false)
        #expect(await bare.tell.place(ReplyCue(action: .point, target: .control(1), at: 0)).outcome == .unresolved(.control(1)))
        #expect(await bare.tell.place(ReplyCue(action: .point, target: .pixel(x: 5, y: 5, display: nil), at: 0)).outcome == .unresolved(.pixel(x: 5, y: 5, display: nil)))
        #expect(await tell.place(ReplyCue(action: .point, at: 0)).outcome == .unresolved(nil))
        #expect(log.drawn.isEmpty && log.glides.isEmpty && bare.log.drawn.isEmpty)
    }

    @Test func aTextCueUsesTheScreenLocator() async {
        let (tell, log) = rig(found: ["Save": CGRect(x: 1_500, y: 40, width: 60, height: 20)])
        let hit = await tell.place(ReplyCue(action: .point, target: .text("Save"), at: 0)).outcome
        #expect(hit == .drawn(frame: CGRect(x: 1_500, y: 40, width: 60, height: 20), grounded: true))
        #expect(await tell.place(ReplyCue(action: .point, target: .text("Nope"), at: 0)).outcome == .unresolved(.text("Nope")))
        #expect(log.searched == ["Save", "Nope"] && log.drawn.count == 1)
    }

    @Test func aPixelSnapsToTheControlUnderItAndMapsAtAnyScale() async {
        let (tell, log) = rig()
        let pixel = await tell.place(ReplyCue(action: .point, target: .pixel(x: 280, y: 130, display: nil), at: 0)).outcome
        #expect(pixel == .drawn(frame: export, grounded: true))
        let near = await tell.place(ReplyCue(action: .point, target: .pixel(x: 380, y: 130, display: nil), at: 0)).outcome
        #expect(near == .drawn(frame: export, grounded: true), "A few points off still finds the control")
        #expect(log.glides.count == 2)
    }

    @Test func aPixelOverNothingIsDrawnAsABareArrowAndFlaggedUngrounded() async {
        let (tell, log) = rig()
        let outcome = await tell.place(ReplyCue(action: .point, target: .pixel(x: 1_200, y: 1_000, display: nil), at: 0)).outcome
        let point = CGPoint(x: 100 + 1_200 * 800.0 / 1_600, y: 50 + 1_000 * 600.0 / 1_200)
        #expect(outcome == .drawn(frame: CGRect(origin: point, size: .zero), grounded: false))
        #expect(log.drawn[0].kind == .arrow && log.drawn[0].anchor == .point(point))
        #expect(log.glides == [point])
    }

    @Test func aPixelOutsideThePictureIsNotDrawn() async {
        let (tell, log) = rig()
        #expect(await tell.place(ReplyCue(action: .point, target: .pixel(x: 1_601, y: 10, display: nil), at: 0)).outcome == .unresolved(.pixel(x: 1_601, y: 10, display: nil)))
        #expect(log.drawn.isEmpty)
    }

    @Test func aDisplayPixelIsAScreenPointOnThatDisplay() async {
        let (tell, log) = rig()
        let outcome = await tell.place(ReplyCue(action: .ink, mark: .circle, target: .pixel(x: 100, y: 200, display: 2), at: 0)).outcome
        #expect(outcome == .drawn(frame: CGRect(x: 1_540, y: 0, width: 0, height: 0), grounded: false))
        #expect(log.drawn[0].kind == .circle && log.glides.isEmpty, "Ink alone leaves the cursor where it is")
        #expect(await tell.place(ReplyCue(action: .point, target: .pixel(x: 100, y: 200, display: 3), at: 0)).outcome == .unresolved(.pixel(x: 100, y: 200, display: 3)))
        #expect(await tell.place(ReplyCue(action: .point, target: .pixel(x: 9_000, y: 200, display: 1), at: 0)).outcome == .unresolved(.pixel(x: 9_000, y: 200, display: 1)))
    }

    @Test func inkMarksMapToBoardKindsAndGetFreshIds() async {
        let (tell, log) = rig()
        for mark in [ReplyCue.Mark.box, .arrow, .circle, .underline] { _ = await tell.place(ReplyCue(action: .ink, mark: mark, target: .control(1), at: 0)).outcome }
        #expect(log.drawn.map(\.kind) == [.box, .arrow, .circle, .line])
        #expect(Set(log.drawn.map(\.id)).count == 4)
        #expect(log.glides.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func clearAsksTheBoardToDropOnlyItsOwnInk() async {
        let (tell, log) = rig()
        tell.receive(ReplyCue(action: .clear, at: 0))
        while log.erased == 0 { await Task.yield() }
        #expect(log.erased == 1 && log.drawn.isEmpty)
    }
}
