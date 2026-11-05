import MarkdownUI
import Synchronization
import SwiftUI

/// Which glyphs of a growing reply are still fading in. Glyphs are counted across the whole message in reading
/// order; everything below `settled` is fully visible and the chunks cover the rest, one per arrival.
struct GlyphReveal: Equatable, Sendable {
    struct Chunk: Equatable, Sendable {
        let start: Int
        let count: Int
        let born: Double

        /// Neighbouring glyphs start `glyphDelay` apart (about 35 ms per word), squeezed so one arrival never staggers past `maxStagger`.
        var delay: Double { min(GlyphReveal.glyphDelay, GlyphReveal.maxStagger / Double(count)) }
        var finish: Double { born + delay * Double(count - 1) + RickMotion.wordFadeDuration }
    }

    static let glyphDelay = 0.006
    static let maxStagger = 0.3
    /// An arrival larger than this animates only its newest glyphs, so a stall or a reload never fades a whole page.
    static let maxAnimated = 240
    /// Every frame of a fade repaints the whole message, which measured too slow past about 900 words, so a longer reply stops fading.
    static let maxFaded = 5000

    private(set) var total = 0
    private(set) var chunks: [Chunk] = []

    var settled: Int { chunks.first?.start ?? total }

    /// A first arrival over `maxAnimated` is text the view already held when it appeared mid-stream, so it shows at once.
    mutating func grow(to count: Int, at time: Double) {
        if count < total { truncate(to: count) }
        guard count > total else { return }
        if count > Self.maxFaded {
            chunks = []
            total = count
            return
        }
        var start = total
        if count - total > Self.maxAnimated {
            start = total == 0 ? count : count - Self.maxAnimated
            trim(below: start)
        }
        if start < count { chunks.append(Chunk(start: start, count: count - start, born: time)) }
        total = count
        while let first = chunks.first, first.finish <= time { chunks.removeFirst() }
    }

    /// 0 until the glyph's turn, then eased up to 1. A glyph that has not been counted yet stays hidden.
    func progress(of glyph: Int, at time: Double) -> Double {
        if glyph < settled { return 1 }
        guard glyph < total, let chunk = chunks.last(where: { $0.start <= glyph }) else { return 0 }
        let linear = (time - chunk.born - chunk.delay * Double(glyph - chunk.start)) / RickMotion.wordFadeDuration
        let clamped = min(max(linear, 0), 1)
        return 1 - (1 - clamped) * (1 - clamped)
    }

    private mutating func truncate(to count: Int) {
        chunks = chunks.compactMap { $0.start < count ? Chunk(start: $0.start, count: min($0.count, count - $0.start), born: $0.born) : nil }
        total = count
    }

    private mutating func trim(below start: Int) {
        chunks = chunks.compactMap { chunk in
            let end = chunk.start + chunk.count
            return end > start ? Chunk(start: max(chunk.start, start), count: end - max(chunk.start, start), born: chunk.born) : nil
        }
    }
}

/// Identifies one text without seeing its string. The glyph count and the widths of the first glyphs stay put when the
/// window resizes, and the head stays put while the text grows.
private struct TextKey: Hashable {
    static let headLength = 16

    let count: Int
    let head: [Int]

    init(_ layout: Text.Layout) {
        count = layout.characterCount
        head = layout.lazy.flatMap { $0 }.flatMap { $0 }.prefix(Self.headLength).map { Int(($0.typographicBounds.width * 8).rounded()) }
    }

    /// Whether this is the text `earlier` was before it grew.
    func extends(_ earlier: TextKey) -> Bool {
        count >= earlier.count && zip(head, earlier.head).allSatisfy(==)
    }
}

private extension Text.Layout {
    var firstCharacter: CharacterIndex? { first?.first?.characterIndices.min() }

    /// Characters laid out here, found from the first and last lines so measuring stays cheap for long texts.
    var characterCount: Int {
        guard let firstCharacter, let last = last?.flatMap(\.characterIndices).max() else { return 0 }
        return firstCharacter.distance(to: last) + 1
    }
}

/// Reveal state shared by the measuring pass and the renderer, which run at different moments of one frame.
private final class RevealBox: Sendable {
    struct State {
        var reveal = GlyphReveal()
        /// Every measured text with the number of glyphs before it.
        var anchors: [TextKey: Int] = [:]
        /// The last text, the one that grows.
        var tail: (key: TextKey, base: Int)?

        /// Where an unmeasured text starts: after the tail it extends, else past every counted glyph so all of it starts hidden.
        func fallbackBase(for key: TextKey) -> Int {
            guard let tail, key.extends(tail.key) else { return reveal.total }
            return tail.base
        }
    }

    let state = Mutex(State())
}

/// Draws the glyphs of a reply as `box` says. Without a box it draws plain.
private struct WordFadeRenderer: TextRenderer {
    let box: RevealBox?
    /// Changes every frame so each tick redraws.
    let frame: Int

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        guard let box, let origin = layout.firstCharacter else {
            for line in layout { context.draw(line) }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let key = TextKey(layout)
        let (reveal, known, base) = box.state.withLock { ($0.reveal, $0.anchors[key], $0.anchors[key] ?? $0.fallbackBase(for: key)) }
        if let known, known + key.count <= reveal.settled {
            for line in layout { context.draw(line) }
            return
        }
        for line in layout {
            for run in line {
                let characters = run.characterIndices
                var i = 0
                while i < run.count {
                    let progress = reveal.progress(of: base + origin.distance(to: characters[min(i, characters.count - 1)]), at: now)
                    if progress >= 1 {
                        var end = i + 1
                        while end < run.count, reveal.progress(of: base + origin.distance(to: characters[min(end, characters.count - 1)]), at: now) >= 1 { end += 1 }
                        context.draw(run[i..<end])
                        i = end
                        continue
                    }
                    if progress > 0 {
                        var glyph = context
                        glyph.opacity = progress
                        glyph.translateBy(x: 0, y: RickMotion.wordFadeRise * (1 - progress))
                        glyph.draw(run[i..<i + 1])
                    }
                    i += 1
                }
            }
        }
    }
}

/// One frame per display refresh until `until`, then nothing: the timeline stops with the last fade.
private struct FadeSchedule: TimelineSchedule {
    let until: Date

    func entries(from start: Date, mode: Mode) -> some Sequence<Date> {
        let frames = max(0, Int((until.timeIntervalSince(start) * 60).rounded(.up)))
        return (0...frames).lazy.map { start.addingTimeInterval(Double($0) / 60) }
    }
}


extension EnvironmentValues {
    /// Words a second a spoken reply is shown at, or nil when nothing is being said.
    @Entry var replyPace: @MainActor () -> Double? = { nil }
}

/// Equatable so the per-frame redraws never rebuild the Markdown tree, only the renderer around it.
struct ReplyMarkdown: View, Equatable {
    let text: String

    var body: some View { Markdown(text).markdownTheme(.rick) }
}

/// What a reply part shows while it streams: the text `WordPacer` has released, cut into settled pieces and a live
/// tail by `SettledPrefix`. One snapshot never reaches the screen directly; a clock that runs only while words are
/// queued publishes each release, so the view changes once per release and not at all between them.
/// The pieces stay put when the stream ends and merge into one after the last fade, so nothing is rebuilt at either end.
@MainActor @Observable
final class StreamFlow {
    struct Piece: Equatable {
        let text: String
        /// Space above the piece.
        let gap: CGFloat
    }

    /// Frame rate of the release clock.
    private static let tick = 1.0 / 60
    /// The longest a released word takes to finish fading.
    private static let fadeSpan = GlyphReveal.maxStagger + RickMotion.wordFadeDuration

    private(set) var pieces: [Piece]
    /// When the newest released words finish fading.
    private(set) var fadeEnd = Date.distantPast
    /// False for a reply that arrived finished, which has nothing to pace or fade.
    private(set) var animated = false

    @ObservationIgnored private var text: String
    @ObservationIgnored private var pacer = WordPacer()
    @ObservationIgnored private var settled = SettledPrefix()
    @ObservationIgnored private var clock: Task<Void, Never>?
    @ObservationIgnored private var lastTick = 0.0
    @ObservationIgnored private var fadeEndUptime = 0.0
    @ObservationIgnored private var merged = false
    @ObservationIgnored private var pace: @MainActor () -> Double? = { nil }

    init(text: String, streaming: Bool) {
        self.text = text
        pieces = streaming ? [] : [Piece(text: text, gap: 0)]
    }

    func update(_ text: String, streaming: Bool, pace: @escaping @MainActor () -> Double? = { nil }) {
        self.text = text
        self.pace = pace
        guard animated || streaming else {
            if pieces.first?.text != text { pieces = [Piece(text: text, gap: 0)] }
            return
        }
        if pacer.isDrained { lastTick = ProcessInfo.processInfo.systemUptime }
        if !animated { animated = true }
        merged = false
        pacer.update(text, final: !streaming)
        clock?.cancel()
        clock = Task { [weak self] in await self?.run() }
    }

    /// O(words released) per tick. Sleeps for tick only while words are queued, otherwise until the next settle or merge.
    private func run() async {
        while !Task.isCancelled {
            let now = ProcessInfo.processInfo.systemUptime
            let released = pacer.advance(by: min(0.1, now - lastTick), pace: pace())
            lastTick = now
            publish(at: now, released: released)
            guard let wait = nextWake(after: now) else { return }
            try? await Task.sleep(for: .seconds(wait))
        }
    }

    private func nextWake(after now: Double) -> Double? {
        if !pacer.isDrained { return Self.tick }
        let due = [settled.due, pacer.isFinal && !merged ? fadeEndUptime : nil].compactMap { $0 }.min()
        return due.map { max(Self.tick, $0 - now) }
    }

    private func publish(at now: Double, released: Bool) {
        if released {
            fadeEndUptime = now + Self.fadeSpan
            fadeEnd = Date(timeIntervalSinceNow: Self.fadeSpan)
        }
        let finished = pacer.isFinal && pacer.isDrained && now >= fadeEndUptime
        guard released || finished && !merged || settled.due.map({ $0 <= now }) == true else { return }
        let bytes = text.utf8.prefix(pacer.shown)
        if finished {
            merged = true
            pieces = [Piece(text: String(decoding: bytes, as: UTF8.self), gap: 0)]
            return
        }
        let shown = String(decoding: bytes, as: UTF8.self)
        if released { settled.update(shown, now: now) } else { settled.promote(now: now) }
        let ends = settled.cuts.map { min($0.offset, bytes.count) } + [bytes.count]
        let next = ends.indices.map { piece in
            let start = piece == 0 ? 0 : ends[piece - 1]
            return Piece(text: String(decoding: bytes.dropFirst(start).prefix(ends[piece] - start), as: UTF8.self),
                         gap: piece == 0 ? 0 : settled.cuts[piece - 1].gap)
        }
        if next != pieces { pieces = next }
    }
}

/// A reply's Markdown text. While it streams, `StreamFlow` paces its words and each newly released word fades in.
/// Every piece is the same view whether it is live, settled or finished, so no identity changes when a piece settles
/// or the stream starts or ends; only the live tail repaints per frame. Under Reduce Motion nothing fades.
struct FadingMarkdown: View {
    let text: String
    let streaming: Bool

    @State private var box = RevealBox()
    @State private var flow: StreamFlow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.replyPace) private var replyPace

    init(text: String, streaming: Bool) {
        self.text = text
        self.streaming = streaming
        _flow = State(initialValue: StreamFlow(text: text, streaming: streaming))
    }

    var body: some View {
        let fades = flow.animated && !reduceMotion
        let pieces = flow.pieces, fadeEnd = flow.fadeEnd
        VStack(alignment: .leading, spacing: 0) {
            ForEach(pieces.indices, id: \.self) { piece in
                let live = fades && piece == pieces.count - 1
                TimelineView(FadeSchedule(until: live ? fadeEnd : .distantPast)) { context in
                    ReplyMarkdown(text: pieces[piece].text).equatable()
                        .textRenderer(WordFadeRenderer(box: live ? box : nil, frame: live ? Int(context.date.timeIntervalSinceReferenceDate * 60) : 0))
                }
                .padding(.top, pieces[piece].gap)
            }
        }
        .onPreferenceChange(Text.LayoutKey.self) { layouts in
            if fades { MainActor.assumeIsolated { measure(layouts) } }
        }
        .onChange(of: text, initial: true) { flow.update(text, streaming: streaming, pace: replyPace) }
        .onChange(of: streaming) { flow.update(text, streaming: streaming, pace: replyPace) }
    }

    private func measure(_ layouts: [Text.LayoutKey.AnchoredLayout]) {
        let now = ProcessInfo.processInfo.systemUptime
        let keys = layouts.map { TextKey($0.layout) }
        box.state.withLock { state in
            state.reveal.grow(to: keys.reduce(0) { $0 + $1.count }, at: now)
            state.anchors = [:]
            var base = 0
            for key in keys {
                if state.anchors[key] == nil || base + key.count > state.reveal.settled { state.anchors[key] = base }
                state.tail = (key, base)
                base += key.count
            }
        }
    }
}
