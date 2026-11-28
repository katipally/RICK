import CoreGraphics
import CoreText
import Foundation
import Testing
import RHome
import os
import RChat
@testable import RComputer

private func page(_ lines: [String], width: Int = 900, left: Int = 40) -> CGImage {
    let height = 80 * lines.count + 40
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let attributes: [NSAttributedString.Key: Any] = [NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 44, nil),
                      NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)]
    for (index, text) in lines.enumerated() {
        context.textPosition = CGPoint(x: CGFloat(left), y: CGFloat(height - 80 * (index + 1)))
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes)), context)
    }
    return context.makeImage()!
}

@Test func theLimitCountsOnlyTheLinesThatHoldTheSubstring() async {
    let image = page(["Weather today", "Inbox messages", "Calendar events", "Notes folder", "Save Draft"])
    let found = await DesktopOCR.recognize(image, limit: 2, substring: "save")
    #expect(found.count == 1 && found.first?.text.contains("Save") == true)
    let unfiltered = await DesktopOCR.recognize(image, limit: 2)
    #expect(unfiltered.count == 2)
}

private let longLine = "alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima"

@Test func aLineTwoTilesEachHoldPartOfIsReadOnceAndWhole() async {
    let image = page([longLine, "short"], width: 3200, left: 900)
    let found = await DesktopOCR.recognize(image, limit: .max)
    let line = found.filter { $0.text.contains("alpha") || $0.text.contains("lima") }
    #expect(line.count == 1)
    #expect(line.first?.text.split(separator: " ").map(String.init) == longLine.split(separator: " ").map(String.init))
    let hotel = await DesktopOCR.recognize(image, limit: .max, substring: "hotel")
    #expect(hotel.count == 1)
    if let box = hotel.first, let whole = line.first { #expect(box.rect.width < whole.rect.width / 3 && whole.rect.contains(CGPoint(x: box.rect.midX, y: box.rect.midY))) }
}

@Test func aCancelledReadSkipsTheTilesItHasNotStarted() async {
    let image = page([longLine], width: 6000, left: 100)
    let task = Task { await DesktopOCR.recognize(image, limit: .max) }
    task.cancel()
    #expect(await task.value.isEmpty)
}

// MARK: Against a recognizer that stands in for Vision

private func blank(width: Int, height: Int = 100) -> CGImage {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()!
}

private struct TileFailure: Error {}

/// Its own queue, so a read here never waits behind the real ones other tests make on the shared one.
private func alone() -> DispatchQueue { DispatchQueue(label: "rick.ocr.test.\(UUID().uuidString)") }

/// A line of words at the given image-pixel x ranges, reported in the fractions of `tile` that Vision uses.
private func line(_ words: [(String, ClosedRange<CGFloat>)], in tile: CGRect, y: CGFloat = 40, height: CGFloat = 20) -> RecognizedLine {
    @Sendable func fraction(_ x: ClosedRange<CGFloat>) -> CGRect {
        CGRect(x: (x.lowerBound - tile.minX) / tile.width, y: 1 - (y + height - tile.minY) / tile.height, width: (x.upperBound - x.lowerBound) / tile.width, height: height / tile.height)
    }
    let text = words.map(\.0).joined(separator: " ")
    let starts = words.indices.map { index in words[..<index].reduce(0) { $0 + $1.0.count + 1 } }
    let whole = words.first!.1.lowerBound...words.last!.1.upperBound
    return RecognizedLine(text: text, box: fraction(whole), boxOf: { range in
        let at = text.distance(from: text.startIndex, to: range.lowerBound)
        return starts.firstIndex(of: at).map { fraction(words[$0].1) }
    })
}

@Test func whenEveryTileFailsTheReadIsUnavailableNotEmpty() async {
    let result = await DesktopOCR.readText(blank(width: 3_000), limit: .max, recognizer: { _, _ in throw TileFailure() }, on: alone())
    #expect(result.tiles == 2 && result.tilesRead == 0 && result.lines.isEmpty)
    #expect(result.unavailable?.contains("could not read 2 of 2") == true, "\(result.unavailable ?? "nil")")
}

@Test func anImageWithNoTextIsReadAndEmptyWhichIsNotUnavailable() async {
    let result = await DesktopOCR.readText(blank(width: 3_000), limit: .max, recognizer: { _, _ in [] }, on: alone())
    #expect(result.tilesRead == 2 && result.unavailable == nil && result.shortfall == nil && result.lines.isEmpty)
}

@Test func theTilesThatWereReadSurviveATileThatFailed() async {
    let result = await DesktopOCR.readText(blank(width: 3_000), limit: .max, recognizer: { _, tile in
        if tile.minX > 0 { throw TileFailure() }
        return [line([("hello", 100...180)], in: tile)]
    }, on: alone())
    #expect(result.tilesRead == 1 && result.unavailable == nil)
    #expect(result.lines.map(\.text) == ["hello"] && result.shortfall?.contains("1 of 2") == true)
}

@Test func aReadThatRunsOutOfTimeReturnsTheTilesItFinishedAndSkipsTheRest() async {
    let started = OSAllocatedUnfairLock(initialState: 0)
    let cores = ProcessInfo.processInfo.activeProcessorCount
    let width = 1_792 * (cores * 3) + 256
    let image = blank(width: width)
    let grid = DesktopOCR.tiles(of: CGSize(width: width, height: 100), edge: ImageBudget.maxEdge)
    #expect(grid.count > cores)
    let clock = ContinuousClock()
    let begin = clock.now
    let result = await DesktopOCR.readText(image, limit: .max, recognizer: { _, tile in
        started.withLock { $0 += 1 }
        if tile.minX > 0 { Thread.sleep(forTimeInterval: 2) }
        return [line([("first", tile.minX + 100...tile.minX + 180)], in: tile)]
    }, on: alone(), within: .milliseconds(200))
    #expect(clock.now - begin < .milliseconds(1_500), "it came back at the budget, not when the slow tiles did")
    #expect(result.tilesRead >= 1 && result.tilesRead < grid.count && result.lines.contains { $0.text == "first" })
    #expect(result.shortfall?.contains("took too long") == true && result.unavailable == nil)
    #expect(started.withLock { $0 } < grid.count, "tiles not yet started when it gave up were skipped")
}

@Test func aReadThatReadNothingBeforeTheBudgetIsUnavailableAndSaysWhy() async {
    let result = await DesktopOCR.readText(blank(width: 3_000), limit: .max, recognizer: { _, _ in Thread.sleep(forTimeInterval: 2); return [] }, on: alone(), within: .milliseconds(100))
    #expect(result.tilesRead == 0 && result.unavailable?.contains("took too long") == true)
}

@Test func theBudgetGrowsWithTheTilesAndIsLongerThanTheOldFlatSecondForAFourTileDisplay() {
    let display = DesktopOCR.budget(of: CGSize(width: 3_840, height: 2_160))
    #expect(DesktopOCR.tiles(of: CGSize(width: 3_840, height: 2_160), edge: ImageBudget.maxEdge).count == 4)
    #expect(display == RickLimits.Timeouts.ocrBudget(tiles: 4) && display > .milliseconds(1_200))
    #expect(DesktopOCR.budget(of: CGSize(width: 1_000, height: 500)) == RickLimits.Timeouts.ocrBudget(tiles: 1))
    #expect(RickLimits.Timeouts.ocrBudget(tiles: 9) > RickLimits.Timeouts.ocrBudget(tiles: 4))
}

@Test func aLengthJustOverTheEdgeIsTwoEvenTilesNotACopyOfTheFirst() {
    let spans = DesktopOCR.spans(2_049, edge: 2_048)
    #expect(spans.count == 2)
    #expect(spans.allSatisfy { $0.end - $0.start < 1_300 }, "\(spans)")
    #expect((2_048 / 8...2_048 / 8 + spans.count).contains(spans[0].end - spans[1].start), "the overlap is the one fixed share of the edge, give or take rounding")
    #expect(spans[0].start == 0 && spans[1].end == 2_049 && spans[0].coreEnd == spans[1].coreStart)
}

@Test func spansCoverEveryLengthWithBoundedOverlapAndNoTileOverTheEdge() {
    for length in stride(from: 1, through: 20_000, by: 37) {
        let spans = DesktopOCR.spans(length, edge: 2_048)
        #expect(spans.first?.start == 0 && spans.last?.end == length && spans.allSatisfy { $0.end - $0.start <= 2_048 }, "\(length)")
        #expect(zip(spans, spans.dropFirst()).allSatisfy { $0.end - $1.start >= 2_048 / 8 && $0.end - $1.start <= 2_048 / 8 + spans.count }, "\(length)")
        #expect(spans.reduce(0) { $0 + $1.coreEnd - $1.coreStart } == length, "\(length)")
        if length > 2_048 { #expect(spans.count == (length - 256 + 1_791) / 1_792, "\(length)") }
    }
}

@Test func aWordEachTileReadsJustEitherSideOfTheSeamIsReportedOnce() async {
    let image = blank(width: 3_000)
    let grid = DesktopOCR.tiles(of: CGSize(width: 3_000, height: 100), edge: ImageBudget.maxEdge)
    let seam = grid[0].core.maxX
    let result = await DesktopOCR.readText(image, limit: .max, recognizer: { _, tile in
        if tile.minX == 0 { return [line([("go", 900...940), ("to", 960...1_000), ("www.example.com", (seam - 60)...(seam + 50)), ("now", 1_700...1_780), ("tod", 2_000...2_040)], in: tile)] }
        return [line([("to", 960...1_000), ("www.example.com", (seam - 50)...(seam + 60)), ("now", 1_700...1_780), ("today", 2_000...2_200)], in: tile)]
    }, on: alone())
    #expect(result.lines.map(\.text) == ["go to www.example.com now today"], "\(result.lines.map(\.text))")
}
