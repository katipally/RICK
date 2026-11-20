import CoreGraphics
import Foundation
import Testing
@testable import RComputer

private func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect { CGRect(x: x, y: y, width: w, height: h) }

private func near(_ a: CGRect, _ b: CGRect, _ tolerance: CGFloat = 0.001) -> Bool {
    abs(a.minX - b.minX) < tolerance && abs(a.minY - b.minY) < tolerance && abs(a.width - b.width) < tolerance && abs(a.height - b.height) < tolerance
}

// MARK: Coordinates

@Test func visionBoxesFlipToTopLeftPixelsAndBack() {
    for size in [CGSize(width: 1_440, height: 900), CGSize(width: 2_880, height: 1_801), CGSize(width: 333, height: 777)] {
        for normalized in [box(0, 0, 1, 1), box(0.25, 0.1, 0.3, 0.05), box(0.9, 0.9, 0.1, 0.1)] {
            let pixels = RegionDetector.pixelBox(normalized, in: size)
            #expect(pixels.minY >= 0 && pixels.maxY <= size.height + 0.001 && pixels.minX >= 0 && pixels.maxX <= size.width + 0.001)
            let back = box(pixels.minX / size.width, 1 - pixels.maxY / size.height, pixels.width / size.width, pixels.height / size.height)
            #expect(near(back, normalized), "\(normalized) at \(size)")
        }
    }
    #expect(near(RegionDetector.pixelBox(box(0, 0.9, 0.5, 0.1), in: CGSize(width: 100, height: 200)), box(0, 0, 50, 20)), "a box at the top in Vision is at y 0")
}

@Test func anAccessibilityFrameMapsToCapturePixelsAcrossScalesAndNegativeOrigins() {
    for scale in [1.0, 2.0, 3.0] {
        for origin in [CGPoint(x: 0, y: 0), CGPoint(x: -1_920, y: 120), CGPoint(x: 700.5, y: -40)] {
            let window = CGRect(origin: origin, size: CGSize(width: 801, height: 533))
            let capture = CGSize(width: window.width * scale, height: window.height * scale)
            let frame = box(origin.x + 10.5, origin.y + 20.25, 99, 33)
            let pixels = Perception.pixelBox(frame, window: window, capture: capture)
            #expect(near(pixels, box(10.5 * scale, 20.25 * scale, 99 * scale, 33 * scale)))
            let screen = CGPoint(x: window.minX + pixels.midX * window.width / capture.width, y: window.minY + pixels.midY * window.height / capture.height)
            #expect(abs(screen.x - frame.midX) < 0.001 && abs(screen.y - frame.midY) < 0.001, "the center comes back to the same screen point")
        }
    }
    #expect(Perception.pixelBox(box(0, 0, 10, 10), window: .zero, capture: CGSize(width: 10, height: 10)).isNull)
}

@Test func aZoomViewMapsShownPixelsToTheCaptureAndBack() {
    let zoom = ModelView(capture: CGSize(width: 2_880, height: 1_800), region: box(401, 303, 600, 301), size: CGSize(width: 1_200, height: 602))
    for rect in [box(0, 0, 10, 10), box(500.5, 200.25, 31, 17), box(1_190, 590, 10, 12)] {
        #expect(near(zoom.shownRect(zoom.captureRect(rect)), rect))
    }
    let center = zoom.captureRect(box(600, 300, 0, 0)).origin
    #expect(near(box(center.x, center.y, 0, 0), box(701, 453, 0, 0)))
}

// MARK: Merge

@Test func twoBoxesOfOneKindAtTheDuplicateOverlapAreOneAndFarOnesStayTwo() {
    let same = RegionMerge.merge([Region(box: box(100, 100, 100, 40), kind: .control), Region(box: box(104, 102, 100, 40), kind: .control, ax: "s00000001:5")])
    #expect(same.count == 1 && same[0].ax == "s00000001:5", "the one that carries a token wins")
    #expect(RegionMerge.iou(box(100, 100, 100, 40), box(104, 102, 100, 40)) >= RegionMerge.duplicateIoU)
    let apart = RegionMerge.merge([Region(box: box(100, 100, 100, 40), kind: .control), Region(box: box(150, 100, 100, 40), kind: .control)])
    #expect(apart.count == 2, "a third of the area shared is not a duplicate")
    let kinds = RegionMerge.merge([Region(box: box(100, 100, 100, 40), kind: .control), Region(box: box(100, 100, 100, 40), kind: .text, label: "Save")])
    #expect(kinds.count == 1 && kinds[0].kind == .control && kinds[0].label == "Save", "a text box and a control are not duplicates of each other: the text labels the control")
}

@Test func aDuplicateTextLineFromOverlappingTilesKeepsTheLongerRead() {
    let lines = RegionMerge.merge([Region(box: box(10, 10, 200, 20), kind: .text, label: "Open the file"), Region(box: box(12, 10, 198, 20), kind: .text, label: "Open the fil")])
    #expect(lines.count == 1 && lines[0].label == "Open the file")
}

@Test func textInsideALabelSizedBoxBecomesItsLabel() {
    let merged = RegionMerge.merge([Region(box: box(100, 100, 120, 32), kind: .control), Region(box: box(125, 108, 70, 15), kind: .text, label: "Save")])
    #expect(merged.count == 1 && merged[0].kind == .control && merged[0].label == "Save", "\(merged)")
}

@Test func textInALargeBoxStaysItsOwnRowWithTheBoxAsParent() {
    let merged = RegionMerge.merge([Region(box: box(0, 0, 800, 600), kind: .control), Region(box: box(300, 20, 70, 15), kind: .text, label: "Title")])
    #expect(merged.count == 2)
    let text = merged.first { $0.kind == .text }, panel = merged.firstIndex { $0.kind == .control }
    #expect(text?.label == "Title" && text?.parent == panel && merged[panel ?? 0].label.isEmpty)
}

@Test func aBoxHoldingManyLinesAdoptsNone() {
    let lines = (0..<4).map { Region(box: box(110, 105 + CGFloat($0) * 4, 60, 3), kind: .text, label: "line \($0)") }
    let merged = RegionMerge.merge([Region(box: box(100, 100, 120, 32), kind: .control)] + lines)
    #expect(merged.filter { $0.kind == .text }.count == 4 && merged.filter { $0.kind == .control }.allSatisfy { $0.label.isEmpty })
}

@Test func theSmallestHoldingBoxIsTheParentAndHolderOfTheOthersIsAContainer() {
    let merged = RegionMerge.merge([Region(box: box(0, 0, 900, 700), kind: .control), Region(box: box(50, 50, 400, 300), kind: .control), Region(box: box(60, 60, 40, 40), kind: .control)])
    let parents = merged.map(\.parent)
    #expect(merged.count == 3 && parents.filter { $0 == nil }.count == 1)
    let leaf = merged.firstIndex { $0.box.width == 40 }!, middle = merged.firstIndex { $0.box.width == 400 }!
    #expect(merged[leaf].parent == middle && merged[middle].parent == merged.firstIndex { $0.box.width == 900 })
}

@Test func aShapeInsideATextLineIsALetterAndOneBesideItIsKept() {
    let merged = RegionMerge.merge([Region(box: box(10, 10, 300, 24), kind: .text, label: "Settings"), Region(box: box(20, 12, 14, 20), kind: .control, glyph: true), Region(box: box(330, 10, 24, 24), kind: .control, glyph: true)])
    #expect(merged.count == 2 && merged.filter { $0.kind == .control }.map(\.box.minX) == [330])
}

@Test func pixelsAlreadyNamedByAnAccessibilityRowAreNotListedAgain() {
    let merged = RegionMerge.merge([Region(box: box(100, 100, 100, 40), kind: .control), Region(box: box(110, 110, 50, 15), kind: .text, label: "Save"), Region(box: box(400, 100, 30, 30), kind: .control)],
                                   excluding: [box(98, 100, 104, 40)])
    #expect(merged.count == 1 && merged[0].box.minX == 400)
}

@Test func mergingThousandsOfBoxesWithAWindowSizedOneKeepsEveryDistinctBox() {
    var regions = (0..<4_000).map { Region(box: box(CGFloat($0 % 80) * 40, CGFloat($0 / 80) * 30, 32, 22), kind: .control) }
    regions.append(Region(box: box(0, 0, 3_200, 1_500), kind: .control))
    let merged = RegionMerge.merge(regions)
    #expect(merged.count == 4_001 && merged.filter { $0.parent != nil }.count == 4_000, "every small box sits in the window-sized one, which stays as a container")
}

@Test func zeroSizedAndEmptyInputsMergeToNothing() {
    #expect(RegionMerge.merge([]).isEmpty)
    #expect(RegionMerge.merge([Region(box: box(5, 5, 0, 10), kind: .control), Region(box: box(.nan, 5, 10, 10), kind: .text, label: "x")]).isEmpty)
}

// MARK: Marks

private func overlaps(_ a: CGRect, _ b: CGRect) -> Bool { a.overlapArea(b) > 0 }

@Test func chipsOfADenseToolbarAreInsideTheImageClearOfEachOtherAndOfTheirOwnBox() {
    let bounds = box(0, 0, 1_280, 800)
    let boxes = (0..<40).map { box(10 + CGFloat($0 % 20) * 60, 10 + CGFloat($0 / 20) * 70, 28, 28) }
    let chips = Marks.place(boxes, font: Marks.fontSize(for: bounds.size), in: bounds)
    #expect(chips.count == boxes.count && chips.map(\.number) == Array(1...40))
    for (index, chip) in chips.enumerated() {
        #expect(bounds.contains(chip.rect), "chip \(chip.number) is inside the image")
        #expect(!boxes[index].contains(chip.rect) && !overlaps(chip.rect, boxes[index]), "chip \(chip.number) leaves its own control visible")
        for other in chips[(index + 1)...] { #expect(!overlaps(chip.rect, other.rect), "chips \(chip.number) and \(other.number)") }
    }
}

@Test func aChipAvoidsTheNeighbourBoxNextToItsBox() {
    let font: CGFloat = 14
    let bounds = box(0, 0, 400, 300)
    let boxes = [box(100, 100, 60, 30), box(100, 60, 60, 30)]
    let chips = Marks.place(boxes, font: font, in: bounds)
    #expect(!overlaps(chips[0].rect, boxes[1]) && !overlaps(chips[0].rect, boxes[0]), "the spot above the first box is taken by the second, so the chip goes elsewhere")
}

@Test func aContainerWithNoRoomOutsideAndBoxesAtTheEdgesStillGetChipsInsideTheImage() {
    let bounds = box(0, 0, 1_000, 700)
    let font: CGFloat = 14
    let chips = Marks.place([box(0, 0, 1_000, 700), box(2, 2, 40, 20), box(960, 680, 38, 18)], font: font, in: bounds)
    #expect(chips.allSatisfy { bounds.contains($0.rect) })
    #expect(chips.count == 3)
}

@Test func markTypeScalesWithTheImageAndEveryColorCarriesWhiteText() {
    #expect(Marks.fontSize(for: CGSize(width: 400, height: 300)) == 12)
    #expect(Marks.fontSize(for: CGSize(width: 2_048, height: 1_200)) > Marks.fontSize(for: CGSize(width: 1_280, height: 800)))
    for index in 0..<40 { #expect(Marks.contrast(Marks.color(index)) >= 4.5, "color \(index)") }
    #expect(Set((0..<20).map { "\(Marks.color($0))" }).count == 20)
}

@Test func marksAreDrawnOnACopyTheSizeOfTheImage() throws {
    let context = try #require(CGContext(data: nil, width: 320, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue))
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(box(0, 0, 320, 200))
    let image = try #require(context.makeImage())
    let drawn = try #require(Marks.draw([box(20, 40, 80, 30), box(150, 100, 60, 40)], grid: GridSpec(for: CGSize(width: 320, height: 200)), on: image))
    #expect(drawn.width == 320 && drawn.height == 200 && drawn !== image)
}

@Test func theGridCoversTheImageAndNamesCellsByLetterAndNumber() {
    let size = CGSize(width: 1_000, height: 640)
    let grid = GridSpec(for: size)
    #expect(GridSpec.range.contains(grid.columns) && GridSpec.range.contains(grid.rows))
    let first = grid.cell("a1", in: size), last = grid.cell(GridSpec.name(column: grid.columns - 1, row: grid.rows - 1), in: size)
    #expect(first?.origin == .zero && abs((last?.maxX ?? 0) - size.width) < 0.001 && abs((last?.maxY ?? 0) - size.height) < 0.001)
    #expect(grid.cell("Z9", in: size) == nil && grid.cell("A0", in: size) == nil && grid.cell("", in: size) == nil && grid.cell("B", in: size) == nil)
    #expect(GridSpec(for: CGSize(width: 50, height: 50)).columns == 3 && GridSpec(for: CGSize(width: 9_000, height: 9_000)).columns == 12)
}

// MARK: Sets, tokens and stale captures

private func set(_ regions: [Region], capture: String = "c00000001", at: ContinuousClock.Instant = .now, limit: Int = Marks.limit) -> PerceptionSet {
    PerceptionSet(id: "s0000002a", capture: capture, view: .whole(CGSize(width: 1_000, height: 800)), regions: regions, grid: nil, notes: [], limit: limit, at: at)
}

private let sample = [Region(box: box(10, 10, 100, 30), kind: .control, label: "Open"), Region(box: box(10, 60, 200, 20), kind: .text, label: "Welcome")]

@Test func marksAreNumberedFromOneInTheSchemeOfAnAccessibilityToken() {
    let marks = set(sample)
    #expect(marks.rows.map(\.token) == ["s0000002a:1", "s0000002a:2"] && marks.rows.allSatisfy { SnapshotRow.isToken($0.token) })
    #expect(marks.line(marks.rows[0]).hasPrefix("s0000002a:1 | vision.control | Open | 10,10,100x30"))
}

@Test func aTokenOfTheCurrentCaptureResolvesToItsRow() {
    let marks = set(sample)
    #expect(marks.check("s0000002a:2", capture: "c00000001") == .row(marks.rows[1]))
}

@Test func aTokenFromAnOlderOrConsumedCaptureIsRefusedAsStale() {
    let marks = set(sample)
    for current in ["c00000002", nil] as [String?] {
        guard case .refused(let why) = marks.check("s0000002a:1", capture: current) else { Issue.record("accepted for \(String(describing: current))"); continue }
        #expect(why.contains("used or replaced"))
    }
}

@Test func marksOlderThanTheLifetimeAreRefusedAndFreshOnesAreNot() {
    let old = set(sample, at: .now - .seconds(61)), fresh = set(sample, at: .now - .seconds(59))
    guard case .refused(let why) = old.check("s0000002a:1", capture: "c00000001") else { Issue.record("accepted after 61 s"); return }
    #expect(why.contains("60 s"))
    #expect(fresh.check("s0000002a:1", capture: "c00000001") == .row(fresh.rows[0]))
    #expect(PerceptionSet.lifetime == .seconds(60))
}

@Test func aNumberNotInTheSetIsRefused() {
    let marks = set(sample)
    for token in ["s0000002a:0", "s0000002a:3", "s0000002b:1", "s0000002a:x"] {
        if case .row = marks.check(token, capture: "c00000001") { Issue.record("accepted \(token)") }
    }
}

@Test func moreRegionsThanTheLimitKeepTheNamedControlsFirstRenumberAndRelinkParents() {
    let regions = [Region(box: box(0, 0, 500, 500), kind: .control, label: "Panel"), Region(box: box(10, 10, 30, 30), kind: .control, parent: 0),
                   Region(box: box(60, 10, 80, 20), kind: .text, label: "Note"), Region(box: box(10, 100, 30, 30), kind: .control, label: "Add", parent: 0),
                   Region(box: box(10, 200, 30, 30), kind: .control, ax: "s00000009:4", parent: 0)]
    let marks = set(regions, limit: 3)
    #expect(marks.rows.count == 3 && marks.omitted == 2)
    #expect(marks.rows.map(\.label) == ["Panel", "Add", ""] && marks.rows.map(\.number) == [1, 2, 3])
    #expect(marks.rows.map(\.parent) == [nil, 1, 1] && marks.rows[0].kind == "container" && marks.rows[2].ax == "s00000009:4")
}

// MARK: Gate

private func rows(_ count: Int, role: String = "AXButton") -> [SnapshotRow] { (0..<count).map { SnapshotRow(token: "s00000001:\($0)", role: role, label: "b\($0)", index: $0) } }

@Test func aWindowWithFewActionableRowsOrADegradedWalkIsThin() {
    let area: CGFloat = 1_200 * 800
    #expect(Perception.isThin(rows(3), windowArea: area, degraded: false))
    #expect(!Perception.isThin(rows(12), windowArea: area, degraded: false))
    #expect(Perception.isThin(rows(12), windowArea: area, degraded: true))
    #expect(Perception.isThin(rows(40, role: "AXStaticText"), windowArea: area, degraded: false), "text rows are not actionable")
    #expect(!Perception.isThin(rows(Perception.thinCeiling), windowArea: 8_000_000, degraded: false), "a huge window never asks for more than the ceiling")
    #expect(!Perception.isThin(rows(Perception.minimumActionable), windowArea: 40_000, degraded: false))
}
