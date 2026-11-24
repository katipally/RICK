import MarkdownUI
import RChat
import RHome
import Synchronization
import SwiftUI

/// Which glyphs of a growing reply are still fading in. Glyphs are counted across the whole message in reading
/// order; everything below `settled` is fully visible and the chunks cover the rest, one per arrival.
/// A few words come into focus one by one; an arrival too big for that is swept in top-down by lines behind a soft edge.
struct GlyphReveal: Equatable, Sendable {
    /// How a glyph draws at a moment: `progress` from hidden (0) to shown (1) in `steps`, so neighbouring glyphs share one draw, and `sharp` when it only fades, without the blur.
    struct Look: Equatable {
        let progress: Double
        let sharp: Bool
    }

    /// The lines an edge sweeps down, counted across the whole reply, and how many it passes a second.
    struct Sweep: Equatable, Sendable {
        let lines: ClosedRange<Int>
        let speed: Double
    }

    struct Chunk: Equatable, Sendable {
        let start: Int
        let count: Int
        let born: Double
        var sweep: Sweep?

        /// Neighbouring glyphs start `glyphDelay` apart (about 35 ms per word), squeezed so one arrival never staggers past `maxStagger`.
        var delay: Double { min(GlyphReveal.glyphDelay, GlyphReveal.maxStagger / Double(count)) }
        var finish: Double {
            guard let sweep else { return born + delay * Double(count - 1) + RickMotion.wordFadeDuration }
            return born + (Double(sweep.lines.count - 1) + GlyphReveal.feather) / sweep.speed
        }
    }

    static let glyphDelay = 0.006
    static let maxStagger = 0.3
    /// An arrival larger than this is swept in instead, so a stall, a reload or a flush never fades a page glyph by glyph.
    static let maxAnimated = 240
    /// Every frame of a fade repaints the whole message, which measured too slow past about 900 words, so a longer reply stops fading word by word. A sweep draws whole lines, so it still runs.
    static let maxFaded = 5000
    /// The sweep of the reference recording: about 11 lines in 0.6 s behind an edge `feather` lines soft, sped up so it never takes longer than `maxSweep`.
    static let sweepRate = 22.0
    static let feather = 2.5
    static let maxSweep = 1.0
    /// The longest a glyph takes from arriving to fully shown.
    static let span = max(maxStagger + RickMotion.wordFadeDuration, maxSweep)
    /// Fine enough that no step shows, coarse enough that a word mid-fade draws in a few layers, not one per glyph.
    private static let steps = 16.0

    private(set) var total = 0
    private(set) var chunks: [Chunk] = []

    var settled: Int { chunks.first?.start ?? total }

    /// Something was counted and all of it has finished arriving.
    func isDone(at time: Double) -> Bool { total > 0 && chunks.allSatisfy { $0.finish <= time } }

    /// `lines` gives the lines an arrival starting at a glyph sweeps down: from its first line, or the first one in view, to the last one in view.
    mutating func grow(to count: Int, at time: Double, lines: (_ start: Int) -> ClosedRange<Int> = { _ in 0...0 }) {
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
    func look(of glyph: Int, line: Int, at time: Double) -> Look {
        if glyph < settled { return Look(progress: 1, sharp: true) }
        guard glyph < total, let chunk = chunks.last(where: { $0.start <= glyph }) else { return Look(progress: 0, sharp: true) }
        let linear = if let sweep = chunk.sweep {
            ((time - chunk.born) * sweep.speed - Double(min(max(line, sweep.lines.lowerBound), sweep.lines.upperBound) - sweep.lines.lowerBound)) / Self.feather
        } else {
            (time - chunk.born - chunk.delay * Double(glyph - chunk.start)) / RickMotion.wordFadeDuration
        }
        let clamped = min(max(linear, 0), 1)
        return Look(progress: ((1 - (1 - clamped) * (1 - clamped)) * Self.steps).rounded() / Self.steps, sharp: chunk.sweep != nil)
    }

    private mutating func truncate(to count: Int) {
        chunks = chunks.compactMap { $0.start < count ? Chunk(start: $0.start, count: min($0.count, count - $0.start), born: $0.born, sweep: $0.sweep) : nil }
        total = count
    }
}

/// Identifies one text without seeing its string. The glyph count and the widths of the first glyphs stay put when the
/// window resizes, and the head stays put while the text grows.
struct TextKey: Hashable {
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
final class RevealBox: Sendable {
    /// Where a text starts among the reply's glyphs and lines.
    struct Base { var glyph = 0, line = 0 }

    struct State {
        var reveal = GlyphReveal()
        /// Every measured text with what comes before it.
        var anchors: [TextKey: Base] = [:]
        /// The last text, the one that grows.
        var tail: (key: TextKey, base: Base)?
        var lines = 0
        /// The share of the reply's height in view, top to bottom.
        var visible: ClosedRange<Double> = 0...1
        /// The first glyphs counted were already shown by an earlier view, so they show at once.
        var instant = false
        /// Nothing of the reply is in view, so nothing draws it and a fade would play to no one.
        var offscreen: Bool { visible.lowerBound >= visible.upperBound }

        /// Where an unmeasured text starts: after the tail it extends, else past everything counted so all of it starts hidden.
        func fallbackBase(for key: TextKey) -> Base {
            guard let tail, key.extends(tail.key) else { return Base(glyph: reveal.total, line: lines) }
            return tail.base
        }
    }

    let state: Mutex<State>

    init(instant: Bool = false) { state = Mutex(State(instant: instant)) }
}

/// Draws the glyphs of a reply as `box` says. Without a box it draws plain.
private struct WordFadeRenderer: TextRenderer {
    let box: RevealBox?
    /// Changes every frame so each tick redraws.
    let frame: Int
    /// What a word blurs from as it comes into focus. 0 under Reduce Motion, which leaves the fade alone.
    let blur: CGFloat

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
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
                    draw(run[i..<end], current, in: &context)
                    (i, current) = (end, next)
                }
            }
        }
    }

    private func draw(_ glyphs: Text.Layout.RunSlice, _ look: GlyphReveal.Look, in context: inout GraphicsContext) {
        guard look.progress < 1 else { return context.draw(glyphs) }
        guard look.progress > 0 else { return }
        var faded = context
        faded.opacity = look.progress
        let radius = look.sharp ? 0 : blur * (1 - look.progress)
        if radius > 0 {
            // A filter draws through a layer as big as the clip, so the clip is kept to the glyphs and the spread of their blur.
            faded.clip(to: Path(glyphs.typographicBounds.rect.insetBy(dx: -2 * radius, dy: -2 * radius)))
            faded.addFilter(.blur(radius: radius))
        }
        faded.draw(glyphs)
    }
}

/// One frame every 1/`rate` second until `until`, then nothing: the timeline stops with the last fade.
private struct FadeSchedule: TimelineSchedule {
    /// A swept line fades in about a tenth of a second, which takes 60 frames a second to draw without steps; Low Power halves it.
    let rate: Double
    let until: Date

    func entries(from start: Date, mode: Mode) -> some Sequence<Date> {
        let frames = max(0, Int((until.timeIntervalSince(start) * rate).rounded(.up)))
        return (0...frames).lazy.map { start.addingTimeInterval(Double($0) / rate) }
    }
}


extension EnvironmentValues {
    /// Where the words a second a spoken reply is shown at come from, or nil when nothing is being said. A reference, so passing it never invalidates a reply.
    @Entry var replyPaceSource: ChatStore?
}

/// Equatable so the per-frame redraws never rebuild the Markdown tree, only the renderer around it.
struct ReplyMarkdown: View, Equatable {
    let text: String

    /// The parse happens when `Markdown` is made, and the equatable wrapper makes it only when this piece's text changed, so a settled piece is parsed once.
    var body: some View {
        let span = Perf.begin(.uiMarkdown)
        defer { Perf.end(span) }
        return Markdown(text).markdownTheme(.rick)
    }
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

    /// How the words of a part are let out. `limit` is the words of the part a voice has said, nil when it cannot tell, so only its rate applies.
    enum Pace: Equatable {
        case own
        /// A text part above has words still to show.
        case waiting
        /// The reply was interrupted: what is shown is all it keeps.
        case frozen
        case voice(rate: Double, limit: Double?)
    }

    /// Period of the release clock. Each release reparses the live tail, so words arrive in batches by elapsed time, not one per frame.
    private static let tick = 1.0 / 20
    /// Seconds the voice's limit may hold still before the text stops waiting for it.
    private static let stall = 4.0
    /// Words the text may lead the voice by, so a word is on screen as it begins to be said.
    private static let lead = 1.0
    /// The longest a released word takes to finish fading.
    private static let fadeSpan = GlyphReveal.span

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
    @ObservationIgnored private var pace: @MainActor () -> Pace = { .own }
    @ObservationIgnored private var reveal: @MainActor (_ shown: String) -> Void = { _ in }
    /// The voice's limit when it last changed, and when.
    @ObservationIgnored private var heard = (limit: -1.0, at: 0.0)
    /// UTF-8 bytes already shown when this flow was made, until its first update lets them out at once. Nil for a reply that arrived finished.
    @ObservationIgnored private var seed: Int?

    /// False when the caller drives `step(at:)` itself, as a test does.
    @ObservationIgnored private let clocked: Bool

    /// `streaming` paces the text from `shown`, what an earlier view of it showed, even if the stream ends before the first update.
    init(text: String, streaming: Bool, shown: String = "", clocked: Bool = true) {
        self.text = text
        self.clocked = clocked
        seed = streaming ? shown.utf8.count : nil
        pieces = streaming ? (shown.isEmpty ? [] : [Piece(text: shown, gap: 0)]) : [Piece(text: text, gap: 0)]
    }

    func update(_ text: String, streaming: Bool, at now: Double = ProcessInfo.processInfo.systemUptime, pace: @escaping @MainActor () -> Pace = { .own },
                reveal: @escaping @MainActor (_ shown: String) -> Void = { _ in }) {
        self.text = text
        self.pace = pace
        self.reveal = reveal
        guard animated || seed != nil else {
            if pieces.first?.text != text { pieces = [Piece(text: text, gap: 0)] }
            return
        }
        if pacer.isDrained { lastTick = now }
        merged = false
        pacer.update(text, final: !streaming)
        if let seed {
            (animated, self.seed) = (true, nil)
            pacer.release(through: seed)
            reveal(String(decoding: text.utf8.prefix(pacer.shown), as: UTF8.self))
        }
        clock?.cancel()
        if clocked { clock = Task { [weak self] in await self?.run() } }
    }

    private func run() async {
        while !Task.isCancelled, let wait = step(at: ProcessInfo.processInfo.systemUptime) {
            try? await Task.sleep(for: .seconds(wait))
        }
    }

    /// One tick of the clock: releases what is due and publishes it. Returns the seconds until the next tick, or nil when the clock can stop.
    /// O(words released). Ticks every `tick` only while words are queued, otherwise at the next settle or merge.
    func step(at now: Double) -> Double? {
        let pace = pace()
        // What is shown is all the reply keeps, so the clock stops until the text changes.
        if pace == .frozen { return nil }
        let released = release(by: min(0.1, now - lastTick), at: now, pace: pace)
        lastTick = now
        publish(at: now, released: released)
        return nextWake(after: now)
    }

    /// Follows the words the voice has said when it can tell, so a sentence is shown as it is heard and the text never runs ahead of it.
    /// A voice that cannot tell sets only a rate; one whose limit holds still for `stall`, or no voice, leaves the pacer its own pace.
    private func release(by seconds: Double, at now: Double, pace: Pace) -> Bool {
        switch pace {
        case .waiting, .frozen: return false
        case .own: return pacer.advance(by: seconds)
        case .voice(let rate, nil): return pacer.advance(by: seconds, pace: rate)
        case .voice(_, let limit?):
            if limit != heard.limit { heard = (limit, now) }
            guard now - heard.at < Self.stall else { return pacer.advance(by: seconds) }
            return pacer.advance(by: seconds, upTo: limit > 0 ? limit + Self.lead : 0)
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
            // The merged text can first draw before it is measured, hidden, with no fade left to draw it again; a few frames redraw it from the measured box.
            fadeEnd = Date(timeIntervalSinceNow: Self.tick)
            pieces = [Piece(text: String(decoding: bytes, as: UTF8.self), gap: 0)]
            return
        }
        let shown = String(decoding: bytes, as: UTF8.self)
        reveal(shown)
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

/// A reply's Markdown text. While it streams, `StreamFlow` paces its words and each newly released word comes into focus.
/// Every piece is the same view whether it is live, settled or finished, so no identity changes when a piece settles
/// or the stream starts or ends; only the live tail repaints per frame. Under Reduce Motion words and sweeps only fade.
/// Every text part of the reply this run streamed gets a `StreamFlow`, so it comes in word by word even when it first shows already finished,
/// unless an earlier view already showed it whole, such as the reply a new turn moves into the history, which has nothing left to reveal and measures nothing.
/// Any other reply shows its text as the one piece, swept in the first time the newest reply is seen whole.
struct FadingMarkdown: View {
    let text: String
    let streaming: Bool
    /// The reply this text is part `part` of, which sets its pace and hears what it shows. Nil for text that belongs to no reply.
    var message: String?
    var part = 0

    /// Hashes of reply texts already shown whole, so reopening the panel never sweeps a reply in twice.
    @MainActor private static var seen: Set<Int> = []

    @State private var box: RevealBox?
    @State private var flow: StreamFlow?
    @State private var sweepEnd = Date.distantPast
    /// When the reply last came back into view, so frames run again and redraw it from the box as it stands.
    @State private var seenAt = Date.distantPast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.replyPaceSource) private var paceSource
    @Environment(\.rickContentHidden) private var hidden
    private let activity = RickActivity.shared

    private var live: Bool { message != nil && paceSource?.liveReplyID == message }
    private var shownBefore: String { message.flatMap { paceSource?.shown(part: part, of: $0) } ?? "" }

    var body: some View {
        let pieces = flow?.pieces ?? (streaming || live ? [StreamFlow.Piece(text: shownBefore, gap: 0)].filter { !$0.text.isEmpty } : [StreamFlow.Piece(text: text, gap: 0)])
        let fadeEnd = flow?.fadeEnd ?? sweepEnd
        let blur = reduceMotion ? 0 : RickMotion.wordFadeBlur
        let stack = VStack(alignment: .leading, spacing: 0) {
            ForEach(pieces.indices, id: \.self) { piece in
                let live = box != nil && piece == pieces.count - 1
                // Out of sight nothing is drawn, so the frames stop; `measure` below keeps the reveal's bookkeeping going.
                TimelineView(FadeSchedule(rate: 1 / activity.frameInterval, until: live && !hidden ? max(fadeEnd, seenAt) : .distantPast)) { context in
                    ReplyMarkdown(text: pieces[piece].text).equatable()
                        .textRenderer(WordFadeRenderer(box: live ? box : nil, frame: live ? Int(context.date.timeIntervalSinceReferenceDate / activity.frameInterval) : 0, blur: blur))
                }
                .padding(.top, pieces[piece].gap)
            }
        }
        Group {
            if let box {
                stack
                    .onPreferenceChange(Text.LayoutKey.self) { layouts in MainActor.assumeIsolated { measure(layouts) } }
                    .onGeometryChange(for: ClosedRange<Double>.self, of: { [hidden] in hidden ? 0...1 : Self.visibleShare($0) }) { share in
                        let returned = box.state.withLock { state in
                            defer { state.visible = share }
                            return state.offscreen && share.lowerBound < share.upperBound
                        }
                        if returned { seenAt = Date(timeIntervalSinceNow: 0.2) }
                    }
            } else {
                stack
            }
        }
        .onChange(of: text, initial: true) { old, new in sync(appearing: old == new) }
        .onChange(of: streaming) { sync(appearing: false) }
    }

    /// The share of this view's height inside the scroll view it sits in, top to bottom. All of it outside one.
    private nonisolated static func visibleShare(_ proxy: GeometryProxy) -> ClosedRange<Double> {
        let height = proxy.size.height
        guard height > 0, let view = proxy.bounds(of: .scrollView) else { return 0...1 }
        // Stepped, so the sub-point drift of a reply that is scrolling or growing never reads as a new value on every pass.
        func step(_ share: Double) -> Double { (share * 64).rounded() / 64 }
        let top = step(min(max(view.minY / height, 0), 1))
        return top...max(top, step(min(max(view.maxY / height, top), 1)))
    }

    private func sync(appearing: Bool) {
        let firstSight = !streaming && Self.seen.insert(text.hashValue).inserted
        let (source, message, part) = (paceSource, message, part)
        let flow: StreamFlow
        if let existing = self.flow {
            flow = existing
        } else if streaming || live && shownBefore.utf8.count < text.utf8.count {
            let shown = shownBefore
            flow = StreamFlow(text: text, streaming: true, shown: shown)
            self.flow = flow
            box = RevealBox(instant: !shown.isEmpty)
        } else {
            if firstSight, appearing, source?.latestAssistant?.reply.parts.contains(.text(text)) == true {
                box = RevealBox()
                sweepEnd = Date(timeIntervalSinceNow: GlyphReveal.span)
            }
            if let message { source?.reveal(text, part: part, of: message) }
            return
        }
        flow.update(text, streaming: streaming, pace: { message.flatMap { source?.pace(part: part, of: $0) } ?? .own },
                    reveal: { shown in if let message { source?.reveal(shown, part: part, of: message) } })
    }

    private func measure(_ layouts: [Text.LayoutKey.AnchoredLayout]) {
        guard let box, !layouts.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let texts = layouts.map { (key: TextKey($0.layout), layout: $0.layout) }
        let lines = texts.reduce(0) { $0 + $1.layout.count }
        let still = reduceMotion
        box.state.withLock { state in
            let visible = state.visible
            state.reveal.grow(to: texts.reduce(0) { $0 + $1.key.count }, at: state.instant || hidden || state.offscreen ? -.infinity : now) { start in
                let first = Self.line(of: start, in: texts)
                guard !still else { return first...first }
                let top = max(first, Int(visible.lowerBound * Double(lines)))
                return top...max(top, Int((visible.upperBound * Double(lines)).rounded(.up)) - 1)
            }
            if state.reveal.total > 0 { state.instant = false }
            state.anchors = [:]
            state.lines = lines
            var base = RevealBox.Base()
            for text in texts {
                if state.anchors[text.key] == nil || base.glyph + text.key.count > state.reveal.settled { state.anchors[text.key] = base }
                state.tail = (text.key, base)
                base.glyph += text.key.count
                base.line += text.layout.count
            }
        }
    }

    /// The line, counted across `texts`, that holds `glyph`. O(lines of the text that holds it).
    private static func line(of glyph: Int, in texts: [(key: TextKey, layout: Text.Layout)]) -> Int {
        var glyphs = 0, lines = 0
        for text in texts {
            if glyph < glyphs + text.key.count, let origin = text.layout.firstCharacter {
                let index = text.layout.firstIndex { line in
                    line.last?.characterIndices.max().map { origin.distance(to: $0) >= glyph - glyphs } ?? false
                }
                return lines + (index ?? max(0, text.layout.count - 1))
            }
            glyphs += text.key.count
            lines += text.layout.count
        }
        return max(0, lines - 1)
    }
}
