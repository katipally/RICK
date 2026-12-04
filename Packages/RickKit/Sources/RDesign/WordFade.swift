import Synchronization
import SwiftUI

/// Which glyphs of a growing reply are still fading in. Glyphs are counted across the whole message in reading
/// order; everything below `settled` is fully visible and the chunks cover the rest, one per arrival.
/// A few words come into focus one by one; an arrival too big for that is swept in top-down by lines behind a soft edge.
public struct GlyphReveal: Equatable, Sendable {
    /// How a glyph draws at a moment: `progress` from hidden (0) to shown (1) in `steps`, so neighbouring glyphs share one draw, and `sharp` when it only fades, without the blur.
    public struct Look: Equatable {
        public let progress: Double
        public let sharp: Bool
    }

    /// The lines an edge sweeps down, counted across the whole reply, and how many it passes a second.
    public struct Sweep: Equatable, Sendable {
        public let lines: ClosedRange<Int>
        public let speed: Double
    }

    public struct Chunk: Equatable, Sendable {
        public let start: Int
        public let count: Int
        public let born: Double
        public var sweep: Sweep?

        /// Neighbouring glyphs start `glyphDelay` apart (about 35 ms per word), squeezed so one arrival never staggers past `maxStagger`.
        public var delay: Double { min(GlyphReveal.glyphDelay, GlyphReveal.maxStagger / Double(count)) }
        public var finish: Double {
            guard let sweep else { return born + delay * Double(count - 1) + RickMotion.wordFadeDuration }
            return born + (Double(sweep.lines.count - 1) + GlyphReveal.feather) / sweep.speed
        }
    }

    public static let glyphDelay = 0.006
    public static let maxStagger = 0.3
    /// An arrival larger than this is swept in instead, so a stall, a reload or a flush never fades a page glyph by glyph.
    public static let maxAnimated = 240
    /// Every frame of a fade repaints the whole message, which measured too slow past about 900 words, so a longer reply stops fading word by word. A sweep draws whole lines, so it still runs.
    public static let maxFaded = 5000
    /// The sweep of the reference recording: about 11 lines in 0.6 s behind an edge `feather` lines soft, sped up so it never takes longer than `maxSweep`.
    public static let sweepRate = 22.0
    public static let feather = 2.5
    public static let maxSweep = 1.0
    /// The longest a glyph takes from arriving to fully shown.
    public static let span = max(maxStagger + RickMotion.wordFadeDuration, maxSweep)
    /// Fine enough that no step shows, coarse enough that a word mid-fade draws in a few layers, not one per glyph.
    private static let steps = 16.0

    public private(set) var total = 0
    public private(set) var chunks: [Chunk] = []

    public init() {}

    public var settled: Int { chunks.first?.start ?? total }

    /// Something was counted and all of it has finished arriving.
    public func isDone(at time: Double) -> Bool { total > 0 && chunks.allSatisfy { $0.finish <= time } }

    /// `lines` gives the lines an arrival starting at a glyph sweeps down: from its first line, or the first one in view, to the last one in view.
    public mutating func grow(to count: Int, at time: Double, lines: (_ start: Int) -> ClosedRange<Int> = { _ in 0...0 }) {
        if count < total { truncate(to: count) }
        guard count > total else { return }
        if count - total > Self.maxAnimated {
            let swept = lines(total)
            let speed = max(Self.sweepRate, (Double(swept.count - 1) + Self.feather) / Self.maxSweep)
            chunks.append(Chunk(start: total, count: count - total, born: time, sweep: Sweep(lines: swept, speed: speed)))
        } else if count > Self.maxFaded {
            chunks = []
        } else {
            chunks.append(Chunk(start: total, count: count - total, born: time))
        }
        total = count
        while let first = chunks.first, first.finish <= time { chunks.removeFirst() }
    }

    /// Hidden until the glyph's turn, then eased up to shown. A glyph that has not been counted yet stays hidden.
    /// A swept glyph takes its turn from its line, so every line below the last in view lands with it.
    public func look(of glyph: Int, line: Int, at time: Double) -> Look {
        if glyph < settled { return Look(progress: 1, sharp: true) }
        guard glyph < total, let chunk = chunk(holding: glyph) else { return Look(progress: 0, sharp: true) }
        let linear = if let sweep = chunk.sweep {
            ((time - chunk.born) * sweep.speed - Double(min(max(line, sweep.lines.lowerBound), sweep.lines.upperBound) - sweep.lines.lowerBound)) / Self.feather
        } else {
            (time - chunk.born - chunk.delay * Double(glyph - chunk.start)) / RickMotion.wordFadeDuration
        }
        let clamped = min(max(linear, 0), 1)
        return Look(progress: ((1 - (1 - clamped) * (1 - clamped)) * Self.steps).rounded() / Self.steps, sharp: chunk.sweep != nil)
    }

    /// The last chunk starting at or before `glyph`. Chunks are in order of start, so this is a binary search, O(log chunks), where a scan per glyph cost O(chunks).
    private func chunk(holding glyph: Int) -> Chunk? {
        var low = 0, high = chunks.count
        while low < high {
            let mid = (low + high) / 2
            if chunks[mid].start <= glyph { low = mid + 1 } else { high = mid }
        }
        return low > 0 ? chunks[low - 1] : nil
    }

    private mutating func truncate(to count: Int) {
        chunks = chunks.compactMap { $0.start < count ? Chunk(start: $0.start, count: min($0.count, count - $0.start), born: $0.born, sweep: $0.sweep) : nil }
        total = count
    }
}

/// Identifies one text without seeing its string. The glyph count and the widths of the first glyphs stay put when the
/// window resizes, and the head stays put while the text grows.
public struct TextKey: Hashable, Sendable {
    static let headLength = 16

    public let count: Int
    let head: [Int]

    public init(_ layout: Text.Layout) {
        count = layout.characterCount
        head = layout.lazy.flatMap { $0 }.flatMap { $0 }.prefix(Self.headLength).map { Int(($0.typographicBounds.width * 8).rounded()) }
    }

    /// Whether this is the text `earlier` was before it grew.
    public func extends(_ earlier: TextKey) -> Bool {
        count >= earlier.count && zip(head, earlier.head).allSatisfy(==)
    }
}

extension Text.Layout {
    public var firstCharacter: CharacterIndex? { first?.first?.characterIndices.min() }

    /// Characters laid out here, found from the first and last lines so measuring stays cheap for long texts.
    var characterCount: Int {
        guard let firstCharacter, let last = last?.flatMap(\.characterIndices).max() else { return 0 }
        return firstCharacter.distance(to: last) + 1
    }
}

/// Reveal state shared by the measuring pass and the renderer, which run at different moments of one frame.
public final class RevealBox: Sendable {
    /// Where a text starts among the reply's glyphs and lines.
    public struct Base: Sendable {
        public var glyph = 0, line = 0
        public init() {}
    }

    public struct State: Sendable {
        public var reveal = GlyphReveal()
        /// Every measured text with what comes before it.
        public var anchors: [TextKey: Base] = [:]
        /// The last text, the one that grows.
        public var tail: (key: TextKey, base: Base)?
        public var lines = 0
        /// The share of the reply's height in view, top to bottom.
        public var visible: ClosedRange<Double> = 0...1
        /// The first glyphs counted were already shown by an earlier view, so they show at once.
        public var instant = false
        /// Nothing of the reply is in view, so nothing draws it and a fade would play to no one.
        public var offscreen: Bool { visible.lowerBound >= visible.upperBound }

        /// Where an unmeasured text starts: after the tail it extends, else past everything counted so all of it starts hidden.
        public func fallbackBase(for key: TextKey) -> Base {
            guard let tail, key.extends(tail.key) else {
                var base = Base()
                (base.glyph, base.line) = (reveal.total, lines)
                return base
            }
            return tail.base
        }
    }

    public let state: Mutex<State>

    public init(instant: Bool = false) {
        var initial = State()
        initial.instant = instant
        state = Mutex(initial)
    }
}

/// Draws the glyphs of a reply as `box` says. Without a box it draws plain.
public struct WordFadeRenderer: TextRenderer {
    let box: RevealBox?
    /// Changes every frame so each tick redraws.
    let frame: Int
    /// What a word blurs from as it comes into focus. 0 under Reduce Motion, which leaves the fade alone.
    let blur: CGFloat

    public init(box: RevealBox?, frame: Int, blur: CGFloat) {
        (self.box, self.frame, self.blur) = (box, frame, blur)
    }

    public func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        guard let box, let origin = layout.firstCharacter else {
            for line in layout { context.draw(line) }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let key = TextKey(layout)
        let (reveal, known, base, placed) = box.state.withLock { ($0.reveal, $0.anchors[key], $0.anchors[key] ?? $0.fallbackBase(for: key), $0.tail.map { key.extends($0.key) } ?? false) }
        // A text not measured yet that is no growth of the tail is the same glyphs regrouped, such as the pieces merging: once every glyph has arrived it draws whole instead of hidden for a frame.
        if known.map({ $0.glyph + key.count <= reveal.settled }) ?? (!placed && reveal.isDone(at: now)) {
            for line in layout { context.draw(line) }
            return
        }
        // Blurred looks collect here and draw as one layer per look, so a frame costs one blur pass per step on screen, not one per stretch of glyphs.
        var blurred: [Blurred] = []
        for (index, line) in layout.enumerated() {
            for run in line where !run.isEmpty {
                let characters = run.characterIndices
                func look(_ i: Int) -> GlyphReveal.Look {
                    reveal.look(of: base.glyph + origin.distance(to: characters[min(i, characters.count - 1)]), line: base.line + index, at: now)
                }
                var i = 0, current = look(0)
                while i < run.count {
                    var end = i + 1, next = current
                    while end < run.count {
                        next = look(end)
                        if next != current { break }
                        end += 1
                    }
                    draw(run[i..<end], current, in: &context, collecting: &blurred)
                    (i, current) = (end, next)
                }
            }
        }
        for group in blurred {
            var faded = context
            faded.opacity = group.look.progress
            faded.clip(to: group.clip)
            faded.addFilter(.blur(radius: group.radius))
            faded.drawLayer { layer in for glyphs in group.glyphs { layer.draw(glyphs) } }
        }
    }

    private struct Blurred {
        let look: GlyphReveal.Look
        let radius: CGFloat
        /// A filter draws through a layer as big as the clip, so the clip is kept to the glyphs and the spread of their blur.
        var clip = Path()
        var glyphs: [Text.Layout.RunSlice] = []
    }

    /// O(1) for a glyph that is shown, hidden or only fading; a blurred one joins its look's layer in O(looks on screen), which the fade's steps bound.
    private func draw(_ glyphs: Text.Layout.RunSlice, _ look: GlyphReveal.Look, in context: inout GraphicsContext, collecting blurred: inout [Blurred]) {
        guard look.progress < 1 else { return context.draw(glyphs) }
        guard look.progress > 0 else { return }
        let radius = look.sharp ? 0 : blur * (1 - look.progress)
        guard radius > 0 else {
            var faded = context
            faded.opacity = look.progress
            return faded.draw(glyphs)
        }
        let at: Int
        if let found = blurred.firstIndex(where: { $0.look == look }) {
            at = found
        } else {
            blurred.append(Blurred(look: look, radius: radius))
            at = blurred.count - 1
        }
        blurred[at].clip.addRect(glyphs.typographicBounds.rect.insetBy(dx: -2 * radius, dy: -2 * radius))
        blurred[at].glyphs.append(glyphs)
    }
}

/// One frame every 1/`rate` second until `until`, then nothing: the timeline stops with the last fade.
public struct FadeSchedule: TimelineSchedule {
    /// A swept line fades in about a tenth of a second, which takes 60 frames a second to draw without steps; Low Power halves it.
    let rate: Double
    let until: Date

    public init(rate: Double, until: Date) { (self.rate, self.until) = (rate, until) }

    public func entries(from start: Date, mode: Mode) -> some Sequence<Date> {
        let frames = max(0, Int((until.timeIntervalSince(start) * rate).rounded(.up)))
        return (0...frames).lazy.map { start.addingTimeInterval(Double($0) / rate) }
    }
}
