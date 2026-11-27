import CoreGraphics
import CoreText
import Foundation
import RChat
import RHome
import Vision
import os

struct DesktopText: Sendable {
    let text: String
    let x: Int
    let y: Int
    /// Image pixels, origin top-left.
    let rect: CGRect
    var description: String { "(\(x),\(y)): \(text)" }
}

/// What reading the text of an image found. A tile Vision could not read, or one the read ran out of time for, leaves the others' lines in place and says why in `shortfall`.
struct ScreenText: Sendable {
    let lines: [DesktopText]
    let tilesRead: Int
    let tiles: Int
    /// Why some of the image was not read, or nil when all of it was.
    let shortfall: String?

    /// Set when nothing could be read at all, which is not the same as an image with no text in it.
    var unavailable: String? { tilesRead == 0 ? shortfall ?? "nothing was read" : nil }
}

/// One line of text as the recognizer reports it. `box` is a fraction of the tile with its origin bottom-left, as Vision gives it; `boxOf` is the same for a range of `text`.
struct RecognizedLine: Sendable {
    let text: String
    let box: CGRect
    var boxOf: @Sendable (Range<String.Index>) -> CGRect? = { _ in nil }
}

public enum DesktopOCR {
    /// Reads the text of `tile`, a part of the image `part` was cut from, given in image pixels.
    typealias Recognizer = @Sendable (_ part: CGImage, _ tile: CGRect) throws -> [RecognizedLine]

    /// Vision blocks its caller, so it runs one request at a time off the cooperative pool, which it would otherwise exhaust. One request fans its tiles out over the cores.
    static let queue = DispatchQueue(label: "rick.ocr", qos: .userInitiated)
    /// Loading the models takes the better part of a minute when cold, so it never sits on `queue`, where a look would wait behind it.
    private static let warmQueue = DispatchQueue(label: "rick.ocr.warm", qos: .utility)
    private static let warmed = OSAllocatedUnfairLock(initialState: false)

    /// Loads Vision's text models, and the capture service's window list, before the first look needs them. A cold process spent about 40 s on its first request, and a timeboxed look gives up after a few seconds. A no-op without Screen Recording,
    /// which a look needs anyway, so a Rick that never reads the screen never pays for the models, and a no-op once started, so it can be called again whenever the grant may have turned up.
    public static func warm() {
        guard CGPreflightScreenCaptureAccess(), warmed.withLock({ let first = !$0; $0 = true; return first }) else { return }
        warmQueue.async { loadModels() }
        // The first window list of a process sets up its link to the capture service, which the first capture would otherwise pay for. It shares no queue with a look.
        Task.detached(priority: .utility) { _ = try? await ScreenshotTimeout.content(excludingDesktopWindows: true, onScreenWindowsOnly: true) }
    }

    static func loadModels() {
        guard let context = CGContext(data: nil, width: 256, height: 64, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 256, height: 64))
        context.setFillColor(gray: 0, alpha: 1)
        let font = CTFontCreateWithName("Helvetica" as CFString, 32, nil)
        context.textPosition = CGPoint(x: 12, y: 20)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: "Rick 42", attributes: [.init(kCTFontAttributeName as String): font])), context)
        guard let image = context.makeImage() else { return }
        _ = try? vision(image, CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }

    static let vision: Recognizer = { image, _ in
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { result -> RecognizedLine? in
            guard let candidate = result.topCandidates(1).first else { return nil }
            nonisolated(unsafe) let text = candidate
            return RecognizedLine(text: candidate.string, box: result.boundingBox, boxOf: { range in (try? text.boundingBox(for: range))?.boundingBox })
        }
    }

    /// Every line of `image` and what could not be read, within `RickLimits.Timeouts.ocr`, or longer for an image of many tiles. A cancelled caller still throws.
    static func read(_ image: CGImage) async throws -> ScreenText {
        let span = Perf.begin(.computerOCR, "px=\(image.width * image.height)")
        defer { Perf.end(span) }
        let text = await readText(image, limit: .max, within: max(RickLimits.Timeouts.ocr, budget(of: CGSize(width: image.width, height: image.height))))
        try Task.checkCancellation()
        return text
    }

    /// How long reading an image of `size` pixels may take: `RickLimits.Timeouts.ocrBudget(tiles:)` for the tiles it is cut into.
    static func budget(of size: CGSize) -> Duration { RickLimits.Timeouts.ocrBudget(tiles: tiles(of: size, edge: ImageBudget.maxEdge).count) }

    /// Set when the caller gives up, so tiles Vision has not started are skipped: Vision cannot be interrupted, but a timed-out read need not hold the queue for the rest of the image.
    /// Holds what each tile found as it finishes, so a read that is cut short still has the tiles that were done.
    private final class Run: Sendable {
        private struct State { var slots: [[Line]?]; var failures: [String] = []; var stopped = false }
        private let state: OSAllocatedUnfairLock<State>
        init(tiles: Int) { state = OSAllocatedUnfairLock(initialState: State(slots: Array(repeating: nil, count: tiles))) }
        var isStopped: Bool { state.withLock { $0.stopped } }
        func stop() { state.withLock { $0.stopped = true } }
        func finish(_ tile: Int, _ lines: [Line]) { state.withLock { $0.slots[tile] = lines } }
        func fail(_ reason: String) { state.withLock { $0.failures.append(reason) } }
        func snapshot() -> (slots: [[Line]?], failures: [String]) { state.withLock { ($0.slots, $0.failures) } }
    }

    /// A line of one tile, in image pixels. `words` are kept only for a line the tile's edge cuts, which another tile may hold the rest of.
    private struct Line: Sendable {
        let tile: Int
        let text: String
        let rect: CGRect
        var words: [Word] = []
        var cutLeft = false
        var cutRight = false
        var isCut: Bool { cutLeft || cutRight }
    }

    private typealias Word = (text: String, rect: CGRect)

    /// Reads `image` at its own resolution and reports positions in a `size`-pixel image, so text stays legible
    /// when the model sees a smaller copy. With `substring`, only lines that hold it are kept, each reporting the box of just those characters, and `limit` counts those lines.
    /// An image longer than `ImageBudget.maxEdge` is read tile by tile: Vision silently returns little or nothing for a whole large image (a 7600x2100 page of 26 px text gave
    /// 100 lines whole against 371 tiled). The tiles are read concurrently, at most one per core, and a line two tiles each hold a part of is joined word by word at the middle of their overlap.
    /// O(pixels) over the tiles, each `ImageBudget.maxEdge` square at most; O(cut lines x lines) to join.
    static func recognize(_ image: CGImage, size: CGSize? = nil, limit: Int = 60, substring: String? = nil, recognizer: @escaping Recognizer = vision, within budget: Duration? = nil) async -> [DesktopText] {
        await readText(image, size: size, limit: limit, substring: substring, recognizer: recognizer, within: budget).lines
    }

    /// `recognize` with what could not be read. After `budget` the tiles not yet read are skipped and the lines of those that were are returned; a cancelled caller stops the rest the same way.
    static func readText(_ image: CGImage, size: CGSize? = nil, limit: Int = 60, substring: String? = nil, recognizer: @escaping Recognizer = vision, on queue: DispatchQueue = DesktopOCR.queue, within budget: Duration? = nil) async -> ScreenText {
        let whole = CGSize(width: image.width, height: image.height)
        let grid = tiles(of: whole, edge: ImageBudget.maxEdge)
        let needle = substring?.folded
        let run = Run(tiles: grid.count)
        let reading: @Sendable () async -> Void = {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in queue.async {
                    DispatchQueue.concurrentPerform(iterations: grid.count) { index in
                        guard !run.isStopped else { return }
                        do { run.finish(index, try lines(in: image, tile: index, of: grid, whole: whole, needle: needle, substring: substring, recognizer: recognizer)) }
                        catch {
                            RickLog.error("Vision text request failed on tile \(index) of \(grid.count): \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]")
                            run.fail(error.localizedDescription)
                        }
                    }
                    done.resume()
                } }
            } onCancel: { run.stop() }
        }
        if let budget { _ = try? await timeboxed(budget, message: "Reading the screen text took too long.", reading) } else { await reading() }
        run.stop()
        let (slots, failures) = run.snapshot()
        let read = slots.compactMap { $0 }.count
        var gaps: [String] = []
        if !failures.isEmpty { gaps.append("Vision could not read \(failures.count) of \(grid.count) parts of it (\(failures[0]))") }
        if read + failures.count < grid.count { gaps.append("reading took too long, so \(read) of \(grid.count) parts were read") }
        return ScreenText(lines: assemble(slots.flatMap { $0 ?? [] }, grid, whole: whole, size: size, limit: limit, needle: needle, substring: substring), tilesRead: read, tiles: grid.count,
                          shortfall: gaps.isEmpty ? nil : gaps.joined(separator: "; "))
    }

    private static func assemble(_ all: [Line], _ grid: [(rect: CGRect, core: CGRect)], whole: CGSize, size: CGSize?, limit: Int, needle: String?, substring: String?) -> [DesktopText] {
        let scaleX = (size?.width ?? whole.width) / whole.width, scaleY = (size?.height ?? whole.height) / whole.height
        let successor = joins(all, grid)
        let followers = Set(successor.values)
        var found: [DesktopText] = []
        for (index, line) in all.enumerated() where found.count < limit && !followers.contains(index) {
            var chain = [index]
            while let next = successor[chain[chain.count - 1]] { chain.append(next) }
            let report = line.isCut ? joined(chain.map { all[$0] }, grid, needle: needle, substring: substring) : (line.text, line.rect)
            guard let (text, rect) = report, chain.count > 1 || grid[line.tile].core.contains(CGPoint(x: rect.midX, y: rect.midY)) else { continue }
            let scaled = CGRect(x: rect.minX * scaleX, y: rect.minY * scaleY, width: rect.width * scaleX, height: rect.height * scaleY)
            found.append(DesktopText(text: String(text.prefix(120)), x: Int(scaled.midX), y: Int(scaled.midY), rect: scaled))
        }
        return found
    }

    private struct TileUnreadable: LocalizedError { var errorDescription: String? { "the part could not be cut from the image" } }

    private static func lines(in image: CGImage, tile index: Int, of grid: [(rect: CGRect, core: CGRect)], whole: CGSize, needle: String?, substring: String?, recognizer: Recognizer) throws -> [Line] {
        let tile = grid[index].rect
        guard let part = tile.size == whole ? image : image.cropping(to: tile) else { throw TileUnreadable() }
        let found = try recognizer(part, tile)
        func inImage(_ box: CGRect) -> CGRect {
            CGRect(x: tile.minX + box.minX * tile.width, y: tile.minY + (1 - box.maxY) * tile.height, width: box.width * tile.width, height: box.height * tile.height)
        }
        return found.compactMap { result -> Line? in
            let text = result.text, rect = inImage(result.box)
            let slack = rect.height * 2
            let left = tile.minX > 0 && rect.minX <= tile.minX + slack, right = tile.maxX < whole.width && rect.maxX >= tile.maxX - slack
            if left || right {
                let words = text.split(separator: " ").compactMap { word -> Word? in
                    result.boxOf(word.startIndex..<word.endIndex).map { (String(word), inImage($0)) }
                }
                return Line(tile: index, text: text, rect: rect, words: words, cutLeft: left, cutRight: right)
            }
            guard needle.map({ $0.isEmpty || text.folded.contains($0) }) ?? true else { return nil }
            var box = result.box
            if let substring, let range = text.range(of: substring, options: [.caseInsensitive, .diacriticInsensitive]), let part = result.boxOf(range) { box = part }
            return Line(tile: index, text: text, rect: inImage(box))
        }
    }

    /// For each line that runs off a tile's right edge, the line of the next tile along that runs in from its left edge on the same row of text. Text cannot overlap itself, so two
    /// cut lines that share pixels of the overlap and most of their height are one line. O(cut lines x lines).
    private static func joins(_ all: [Line], _ grid: [(rect: CGRect, core: CGRect)]) -> [Int: Int] {
        var successor: [Int: Int] = [:]
        for (index, line) in all.enumerated() where line.cutRight {
            let from = grid[line.tile].rect
            guard let next = grid.firstIndex(where: { $0.rect.minY == from.minY && $0.rect.minX > from.minX }) else { continue }
            let best = all.indices.filter { candidate in
                let other = all[candidate]
                return other.tile == next && other.cutLeft && other.rect.minX < line.rect.maxX && !successor.values.contains(candidate)
            }.max { overlap(all[$0].rect, line.rect) < overlap(all[$1].rect, line.rect) }
            if let best, overlap(all[best].rect, line.rect) > min(line.rect.height, all[best].rect.height) / 2 { successor[index] = best }
        }
        return successor
    }

    /// More than half of the smaller box lies inside the other.
    private static func isSamePlace(_ a: CGRect, _ b: CGRect) -> Bool {
        let shared = a.intersection(b)
        return !shared.isNull && shared.width * shared.height > min(a.width * a.height, b.width * b.height) / 2
    }

    private static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat { max(0, min(a.maxY, b.maxY) - max(a.minY, b.minY)) }

    /// The text of `chain`, each part cut at the middle of its overlap with its neighbour, so a word is read from the one tile that holds all of it, and the box of the line, or of the words
    /// that hold `substring`. Nil when the line does not hold it.
    private static func joined(_ chain: [Line], _ grid: [(rect: CGRect, core: CGRect)], needle: String?, substring: String?) -> (String, CGRect)? {
        let candidates = chain.enumerated().flatMap { position, line in
            let core = grid[line.tile].core
            return line.words.filter { (position == 0 || $0.rect.midX >= core.minX) && (position == chain.count - 1 || $0.rect.midX < core.maxX) }
        }
        // A word whose middle falls either side of the seam in the two tiles' readings of it is kept by both; the same text in the same place is one word.
        var words: [Word] = []
        for word in candidates where !(words.last.map { $0.text == word.text && isSamePlace($0.rect, word.rect) } ?? false) { words.append(word) }
        guard !words.isEmpty else { return needle == nil ? (chain[0].text, chain[0].rect) : nil }
        let text = words.map(\.text).joined(separator: " ")
        guard needle.map({ $0.isEmpty || text.folded.contains($0) }) ?? true else { return nil }
        var rect = words.reduce(CGRect.null) { $0.union($1.rect) }
        if let substring, let range = text.range(of: substring, options: [.caseInsensitive, .diacriticInsensitive]) {
            let from = text.distance(from: text.startIndex, to: range.lowerBound), to = text.distance(from: text.startIndex, to: range.upperBound)
            var start = 0
            var held = CGRect.null
            for word in words {
                if start < to && start + word.text.count > from { held = held.union(word.rect) }
                start += word.text.count + 1
            }
            if !held.isNull { rect = held }
        }
        return (text, rect)
    }

    /// Row-major tiles of at most `edge` per side that cover `size`, overlapping by an eighth of `edge` so a line of text cut by one edge is whole in the next. `core` is the part of
    /// a tile that owns the text centred in it: the overlaps are split at their middle, so each line is kept once. O(tiles).
    static func tiles(of size: CGSize, edge: Int) -> [(rect: CGRect, core: CGRect)] {
        let columns = spans(Int(size.width), edge: edge), rows = spans(Int(size.height), edge: edge)
        return rows.flatMap { row in columns.map { column in
            (CGRect(x: column.start, y: row.start, width: column.end - column.start, height: row.end - row.start),
             CGRect(x: column.coreStart, y: row.coreStart, width: column.coreEnd - column.coreStart, height: row.coreEnd - row.coreStart))
        } }
    }

    /// The fewest tiles of at most `edge` that cover `length` with an overlap of `edge / 8` between neighbours, sized equally so none is a sliver of another: 2,049 px is two tiles of
    /// 1,153 px, not a full tile and a copy of it one pixel along.
    static func spans(_ length: Int, edge: Int) -> [(start: Int, end: Int, coreStart: Int, coreEnd: Int)] {
        guard length > edge else { return [(0, length, 0, length)] }
        let overlap = edge / 8
        let count = (length - overlap + edge - overlap - 1) / (edge - overlap)
        let size = (length + (count - 1) * overlap + count - 1) / count
        let starts = (0..<count).map { $0 == count - 1 ? length - size : $0 * (size - overlap) }
        return starts.enumerated().map { index, start in
            let before = index == 0 ? 0 : (start + starts[index - 1] + size) / 2
            let after = index == starts.count - 1 ? length : (starts[index + 1] + start + size) / 2
            return (start, start + size, before, after)
        }
    }
}
