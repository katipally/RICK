import MarkdownUI
import RChat
import RHome
import Synchronization
import SwiftUI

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
        return Markdown(text).markdownTheme(.rick).markdownSoftBreakMode(.lineBreak)
    }
}

/// What a reply part shows while it streams: the text `WordPacer` has released, cut into settled pieces and a live
/// tail by `SettledPrefix`. One snapshot never reaches the screen directly; a clock that runs only while words are
/// queued publishes each release, so the view changes once per release and not at all between them.
/// The pieces stay put when the stream ends, so nothing is rebuilt at either end.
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
    /// Period of the release clock while the reply is out of sight: nothing draws it, so words come out in one batch per period.
    private static let hiddenTick = 0.25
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
    @ObservationIgnored private var lastStep = 0.0
    /// Out of sight, set by the view. Not observed: nothing redraws for it.
    @ObservationIgnored private var hidden = false
    /// The text of each settled piece, so a release decodes only the live tail. Cuts only append, and a piece whose length stops matching is decoded again.
    @ObservationIgnored private var settledPieces: [Piece] = []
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
        pacer.update(text, final: !streaming)
        if let seed {
            (animated, self.seed) = (true, nil)
            pacer.release(through: seed)
            reveal(String(decoding: text.utf8.prefix(pacer.shown), as: UTF8.self))
        }
        // A clock already waiting out of sight picks the new text up on its next tick, so a flush every frame costs one parse per `hiddenTick`.
        if hidden, clock != nil { return }
        restart(after: hidden ? max(0, lastStep + Self.hiddenTick - now) : 0)
    }

    /// The reply came into view or left it. Coming back, the clock runs at once so the reply is current before it is seen.
    func setHidden(_ hidden: Bool) {
        guard hidden != self.hidden else { return }
        self.hidden = hidden
        if !hidden, animated { restart(after: 0) }
    }

    private func restart(after delay: Double) {
        clock?.cancel()
        guard clocked else { return }
        clock = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            await self?.run()
        }
    }

    private func run() async {
        while !Task.isCancelled, let wait = step(at: ProcessInfo.processInfo.systemUptime) {
            try? await Task.sleep(for: .seconds(wait))
        }
        if !Task.isCancelled { clock = nil }
    }

    /// One tick of the clock: releases what is due and publishes it. Returns the seconds until the next tick, or nil when the clock can stop.
    /// O(words released). Ticks every `tick` only while words are queued, otherwise at the next settle.
    func step(at now: Double) -> Double? {
        let pace = pace()
        // What is shown is all the reply keeps, so the clock stops until the text changes.
        if pace == .frozen { return nil }
        let released = release(by: min(hidden ? 1 : 0.1, now - lastTick), at: now, pace: pace)
        (lastTick, lastStep) = (now, now)
        publish(at: now, released: released)
        return nextWake(after: now)
    }

    /// Follows the words the voice has said when it can tell, so a sentence is shown as it is heard and the text never runs ahead of it.
    /// A voice that cannot tell sets only a rate; one whose limit holds still for `stall`, or no voice, leaves the pacer its own pace.
    /// Out of sight nothing fades, so the pacer's own pace gives way to releasing everything due at once, still never past the words the voice has said.
    private func release(by seconds: Double, at now: Double, pace: Pace) -> Bool {
        switch pace {
        case .waiting, .frozen: return false
        case .own: return hidden ? pacer.releaseAll() : pacer.advance(by: seconds)
        case .voice(let rate, nil): return pacer.advance(by: seconds, pace: rate)
        case .voice(_, let limit?):
            if limit != heard.limit { heard = (limit, now) }
            guard now - heard.at < Self.stall else { return hidden ? pacer.releaseAll() : pacer.advance(by: seconds) }
            let allowed = limit > 0 ? limit + Self.lead : 0
            return hidden ? pacer.releaseAll(upTo: allowed) : pacer.advance(by: seconds, upTo: allowed)
        }
    }

    private func nextWake(after now: Double) -> Double? {
        if !pacer.isDrained { return hidden ? Self.hiddenTick : Self.tick }
        return settled.due.map { max(Self.tick, $0 - now) }
    }

    private func publish(at now: Double, released: Bool) {
        if released { fadeEnd = Date(timeIntervalSinceNow: Self.fadeSpan) }
        guard released || settled.due.map({ $0 <= now }) == true else { return }
        let bytes = text.utf8.prefix(pacer.shown)
        let shown = String(decoding: bytes, as: UTF8.self)
        reveal(shown)
        if released { settled.update(shown, now: now) } else { settled.promote(now: now) }
        let ends = settled.cuts.map { min($0.offset, bytes.count) } + [bytes.count]
        let next = ends.indices.map { piece in
            let start = piece == 0 ? 0 : ends[piece - 1]
            let gap = piece == 0 ? 0 : settled.cuts[piece - 1].gap
            if piece < settledPieces.count, piece < ends.count - 1, settledPieces[piece].gap == gap, settledPieces[piece].text.utf8.count == ends[piece] - start { return settledPieces[piece] }
            return Piece(text: String(decoding: bytes.dropFirst(start).prefix(ends[piece] - start), as: UTF8.self), gap: gap)
        }
        settledPieces = Array(next.dropLast())
        if next != pieces { pieces = next }
    }
}

/// The texts each piece last laid out, so measuring a release reads one piece and the settled ones are looked up. A class: writing it never redraws the reply.
@MainActor
private final class MeasuredPieces {
    private(set) var texts: [[(key: TextKey, layout: Text.Layout)]] = []

    func set(_ piece: Int, of count: Int, _ measured: [(key: TextKey, layout: Text.Layout)]) {
        if texts.count != count { texts = Array(texts.prefix(count)) + Array(repeating: [], count: max(0, count - texts.count)) }
        if piece < count { texts[piece] = measured }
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

    /// Hashes of reply texts already shown whole, so reopening the panel never sweeps a reply in twice. Bounded: the oldest are forgotten first.
    @MainActor private static var seen = FIFOSet()
    private static let seenLimit = 512

    @State private var box: RevealBox?
    @State private var flow: StreamFlow?
    @State private var sweepEnd = Date.distantPast
    @State private var measured = MeasuredPieces()
    /// When the reply last came back into view, so frames run again and redraw it from the box as it stands.
    @State private var seenAt = Date.distantPast
    /// The `fadeEnd` that has passed with the stream over. A custom text renderer turns off selection, so a finished piece draws without one until a new release moves `fadeEnd`.
    @State private var settledAt = Date.distantPast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.replyPaceSource) private var paceSource
    @Environment(\.rickContentHidden) private var hidden
    private let activity = RickActivity.shared

    private var live: Bool { message != nil && paceSource?.liveReplyID == message }
    private var shownBefore: String { message.flatMap { paceSource?.shown(part: part, of: $0) } ?? "" }

    var body: some View {
        let pieces = flow?.pieces ?? (streaming || live ? [StreamFlow.Piece(text: shownBefore, gap: 0)].filter { !$0.text.isEmpty } : [StreamFlow.Piece(text: text, gap: 0)])
        let fadeEnd = flow?.fadeEnd ?? sweepEnd
        let blur = reduceMotion || activity.throttled ? 0 : RickMotion.wordFadeBlur
        let stack = VStack(alignment: .leading, spacing: 0) {
            ForEach(pieces.indices, id: \.self) { piece in
                let live = box != nil && piece == pieces.count - 1
                // Out of sight nothing is drawn, so the frames stop; `measure` below keeps the reveal's bookkeeping going.
                measuring(piece: piece, of: pieces.count) {
                    TimelineView(FadeSchedule(rate: 1 / activity.frameInterval, until: live && !hidden ? max(fadeEnd, seenAt) : .distantPast)) { context in
                        if box == nil || !streaming && settledAt == fadeEnd {
                            ReplyMarkdown(text: pieces[piece].text).equatable()
                        } else {
                            ReplyMarkdown(text: pieces[piece].text).equatable()
                                .textRenderer(WordFadeRenderer(box: live ? box : nil, frame: live ? Int(context.date.timeIntervalSinceReferenceDate / activity.frameInterval) : 0, blur: blur))
                        }
                    }
                }
                .padding(.top, pieces[piece].gap)
            }
        }
        Group {
            if let box {
                stack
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
        .onChange(of: hidden) { flow?.setHidden(hidden) }
        .task(id: [fadeEnd.timeIntervalSinceReferenceDate, streaming ? 1 : 0]) {
            guard !streaming else { return }
            let wait = fadeEnd.timeIntervalSinceNow
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            if !Task.isCancelled { settledAt = fadeEnd }
        }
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
        var firstSight = false
        if !streaming {
            // Hashing is O(text), so it runs once a reply is whole and not on every streamed change.
            let key = String(text.hashValue)
            firstSight = !Self.seen.contains(key)
            Self.seen.insert(key, limit: Self.seenLimit)
        }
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
        flow.setHidden(hidden)
        flow.update(text, streaming: streaming, pace: { message.flatMap { source?.pace(part: part, of: $0) } ?? .own },
                    reveal: { shown in if let message { source?.reveal(shown, part: part, of: message) } })
    }

    /// Each piece reports its own layouts, so a release re-reads only the piece that changed. One preference over the whole stack made every release compare and key every piece, O(pieces) per release and O(pieces^2) per reply.
    @ViewBuilder
    private func measuring(piece: Int, of count: Int, @ViewBuilder _ content: () -> some View) -> some View {
        if box != nil {
            content().onPreferenceChange(Text.LayoutKey.self) { layouts in MainActor.assumeIsolated { measure(piece: piece, of: count, layouts) } }
        } else {
            content()
        }
    }

    private func measure(piece: Int, of count: Int, _ layouts: [Text.LayoutKey.AnchoredLayout]) {
        guard let box else { return }
        measured.set(piece, of: count, layouts.map { (key: TextKey($0.layout), layout: $0.layout) })
        let texts = measured.texts.flatMap { $0 }
        guard !texts.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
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
