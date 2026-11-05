import CoreGraphics
import Testing
@testable import RChat
@testable import RComputer

private let screen = CGRect(x: 0, y: 0, width: 1_000, height: 800)

@Test func anArrowWithATargetRunsEdgeToEdgeAndOneWithoutHeadsAtItsAnchor() {
    let from = CGRect(x: 100, y: 100, width: 40, height: 40), to = CGRect(x: 500, y: 100, width: 40, height: 40)
    let joined = BoardGeometry.arrow(from: from, to: to, on: screen)
    #expect(joined.tail == CGPoint(x: 140, y: 120) && joined.tip == CGPoint(x: 500, y: 120))

    let alone = BoardGeometry.arrow(from: from, to: nil, on: screen)
    #expect(from.insetBy(dx: -0.5, dy: -0.5).contains(alone.tip))
    #expect(abs(hypot(alone.tail.x - alone.tip.x, alone.tail.y - alone.tip.y) - 80) < 0.001)
    #expect(alone.tail.x > alone.tip.x && alone.tail.y > alone.tip.y)
}

@Test func anArrowWhoseEndsMeetFallsBackToTheTaillessForm() {
    let spot = CGRect(x: 300, y: 300, width: 20, height: 20)
    let arrow = BoardGeometry.arrow(from: spot, to: spot, on: screen)
    #expect(hypot(arrow.tail.x - arrow.tip.x, arrow.tail.y - arrow.tip.y) > 1)
    let centred = BoardGeometry.arrow(from: CGRect(x: 500, y: 400, width: 0, height: 0), to: nil, on: screen)
    #expect(centred.tail != centred.tip)
}

@Test func aChipSitsBelowThenAboveThenBesideItsAnchorAndNeverLeavesTheArea() {
    let size = CGSize(width: 200, height: 60)
    let middle = CGRect(x: 400, y: 300, width: 100, height: 40)
    #expect(BoardGeometry.origin(of: size, beside: middle, in: screen) == CGPoint(x: 350, y: 348))

    let low = CGRect(x: 400, y: 740, width: 100, height: 40)
    #expect(BoardGeometry.origin(of: size, beside: low, in: screen) == CGPoint(x: 350, y: 672))

    let tall = CGRect(x: 100, y: 10, width: 100, height: 780)
    #expect(BoardGeometry.origin(of: size, beside: tall, in: screen) == CGPoint(x: 208, y: 370))

    let rightEdge = CGRect(x: 880, y: 10, width: 100, height: 780)
    #expect(BoardGeometry.origin(of: size, beside: rightEdge, in: screen) == CGPoint(x: 672, y: 370))

    let corner = CGRect(x: 980, y: 0, width: 20, height: 20)
    let clamped = BoardGeometry.origin(of: size, beside: corner, in: screen)
    #expect(screen.contains(CGRect(origin: clamped, size: size)))
}

@Test func aChipLargerThanTheAreaStillGetsAnOriginInsideIt() {
    let origin = BoardGeometry.origin(of: CGSize(width: 2_000, height: 2_000), beside: CGRect(x: 10, y: 10, width: 5, height: 5), in: screen)
    #expect(origin == .zero)
}

@Test func aCircleRingsItsRectWithRoomForTheCorners() {
    let rect = CGRect(x: 100, y: 100, width: 100, height: 50)
    let ring = BoardGeometry.circle(around: rect)
    #expect(ring == CGRect(x: 80, y: 90, width: 140, height: 70))
    #expect(ring.contains(rect) && ring.midX == rect.midX && ring.midY == rect.midY)
    #expect(BoardGeometry.circle(around: CGRect(x: 50, y: 50, width: 0, height: 0)).width > BoardGeometry.minimumSide)
}

@Test func aLineWithoutATargetUnderlinesItsRectAndOneWithATargetRunsEdgeToEdge() {
    let word = CGRect(x: 100, y: 100, width: 60, height: 20)
    let (start, end) = BoardGeometry.line(from: word, to: nil)
    #expect(start == CGPoint(x: 100, y: 122) && end == CGPoint(x: 160, y: 122))

    let strike = BoardGeometry.line(from: CGRect(x: 100, y: 110, width: 0, height: 0), to: CGRect(x: 160, y: 110, width: 0, height: 0))
    #expect(strike.0 == CGPoint(x: 100, y: 110) && strike.1 == CGPoint(x: 160, y: 110))

    let point = BoardGeometry.line(from: CGRect(x: 300, y: 300, width: 0, height: 0), to: nil)
    #expect(point.1.x - point.0.x == BoardGeometry.minimumSide)
}

@Test func aFreehandStrokeBoundsItsPointsAndAnEmptyOneCoversNothing() {
    let box = BoardGeometry.bounds(of: [CGPoint(x: 30, y: 80), CGPoint(x: 10, y: 20), CGPoint(x: 50, y: 40)])
    #expect(box == CGRect(x: 10, y: 20, width: 40, height: 60))
    #expect(BoardGeometry.bounds(of: [CGPoint(x: 5, y: 7)]) == CGRect(x: 5, y: 7, width: 0, height: 0))
    #expect(BoardGeometry.bounds(of: []) == .zero)
}

@Test func inkSizesFollowTheDisplayDownToAMinimum() {
    #expect(BoardGeometry.strokeWidth(on: CGSize(width: 100, height: 100)) == BoardGeometry.minimumStroke)
    #expect(BoardGeometry.fontSize(on: CGSize(width: 100, height: 100)) == BoardGeometry.minimumFont)
    let small = BoardGeometry.strokeWidth(on: CGSize(width: 1_440, height: 900)), large = BoardGeometry.strokeWidth(on: CGSize(width: 3_840, height: 2_160))
    #expect(large > small && small > BoardGeometry.minimumStroke)
    #expect(BoardGeometry.fontSize(on: CGSize(width: 3_840, height: 900)) == BoardGeometry.fontSize(on: CGSize(width: 1_440, height: 900)))
}

@Test func inkTextSitsAboveABoxBelowWhenThereIsNoRoomAndBeyondAnArrowTail() {
    let size = CGSize(width: 100, height: 20)
    let box = BoardShape.Form.box(CGRect(x: 400, y: 300, width: 200, height: 100))
    #expect(BoardGeometry.textOrigin(of: size, for: box, in: screen) == CGPoint(x: 450, y: 272))

    let top = BoardShape.Form.circle(CGRect(x: 400, y: 5, width: 200, height: 100))
    #expect(BoardGeometry.textOrigin(of: size, for: top, in: screen) == CGPoint(x: 450, y: 113))

    let arrow = BoardShape.Form.arrow(tail: CGPoint(x: 500, y: 300), tip: CGPoint(x: 500, y: 400))
    let beyond = BoardGeometry.textOrigin(of: size, for: arrow, in: screen)
    #expect(beyond == CGPoint(x: 450, y: 272))

    let corner = BoardShape.Form.arrow(tail: CGPoint(x: 990, y: 10), tip: CGPoint(x: 900, y: 100))
    #expect(screen.contains(CGRect(origin: BoardGeometry.textOrigin(of: size, for: corner, in: screen), size: size)))

    let label = BoardShape.Form.label(CGRect(x: 400, y: 300, width: 100, height: 40))
    #expect(BoardGeometry.textOrigin(of: size, for: label, in: screen) == BoardGeometry.origin(of: size, beside: CGRect(x: 400, y: 300, width: 100, height: 40), in: screen))
}

@Test func theClearPillSitsAtTheBottomRightAndNeverLeavesItsArea() {
    let area = CGRect(x: 100, y: 50, width: 1_000, height: 800)
    #expect(BoardGeometry.cornerOrigin(of: CGSize(width: 80, height: 30), in: area) == CGPoint(x: 1_008, y: 808))
    let tiny = BoardGeometry.cornerOrigin(of: CGSize(width: 2_000, height: 2_000), in: area)
    #expect(tiny == area.origin)
}

@Test func unresolvedAndNonFiniteAnchorsCoverNothing() {
    #expect(BoardGeometry.frame(of: .rect(CGRect(x: CGFloat.nan, y: 0, width: 10, height: 10))) == .zero)
    #expect(BoardGeometry.frame(of: .point(CGPoint(x: 5, y: CGFloat.infinity))) == .zero)
    #expect(BoardGeometry.frame(of: .cursor) == .zero)
    #expect(BoardGeometry.frame(of: .rect(CGRect(x: 50, y: 50, width: -10, height: 10))) == CGRect(x: 40, y: 50, width: 10, height: 10))
    #expect(BoardGeometry.minimumBox(CGRect(x: 100, y: 100, width: 0, height: 0)).size == CGSize(width: 16, height: 16))
}

@Test func aDisplayAbovePrimaryAndOneToItsLeftRoundTripBetweenQuartzAndCocoa() {
    let primaryHeight: CGFloat = 900
    for quartz in [CGRect(x: -1_920, y: -200, width: 1_920, height: 1_080), CGRect(x: 0, y: -1_080, width: 1_920, height: 1_080)] {
        let cocoaOrigin = OverlayGeometry.cocoaPoint(CGPoint(x: quartz.minX, y: quartz.maxY), primaryHeight: primaryHeight)
        let back = OverlayGeometry.cocoaPoint(CGPoint(x: cocoaOrigin.x, y: cocoaOrigin.y + quartz.height), primaryHeight: primaryHeight)
        #expect(back == quartz.origin)
        #expect(cocoaOrigin.y == primaryHeight - quartz.maxY)
    }
}
