import Foundation
import FoundationModels
import os
import RHome

/// Keeps one turn's transcript inside the model's context so a turn does not fail because the window is full.
///
/// `entries` is `instructions + earlier turns + this turn`, and `turnStart` is where this turn's request sits. Stages run in
/// order and stop at the first that fits:
/// 1. Prune: tool outputs older than the live round shrink to a stub, oldest first, down to `prunedShare` of the limit so the turns that follow fit without pruning again.
///    What was pruned is kept in `memory`, and every later request starts from the same stubs, so the bytes after a prune do not change from turn to turn.
/// 2. Fold: the oldest turns, then this turn's earlier rounds, become one summary the model writes from a digest; if the
///    model fails or says nothing, the digest itself is the summary. Folding aims at `foldedShare` of the limit, so the turns
///    that follow fit without folding again, and a fold of earlier turns is kept in `memory` for the next turn to start from.
///    A conversation whose prompt cache went cold (`foldsEarly`) folds its earlier turns at the start of the turn once it passes `idleFoldShare` of the limit, without pruning first.
/// 3. Clip: the largest remaining text of the request or the live round is cut in the middle. Only a window too small for the
///    instructions and tool definitions alone, or a request made of attachments, still fails with `contextTooLarge`.
/// The instructions, this turn's request and the live round (the last tool calls and their outputs, which the next model step
/// reads) are never pruned or folded. The first request of the oldest folded turn stays in the digest.
/// A provider's search with its result (`ServerBlock`) is never folded away while a kept call uses a tool it found: both stay, after the summary.
/// Cost: O(n) per rebuild with n entries and O(log n) token counts per stage, so O(n log n) work and O(log n) counts.
struct ContextCompactor: Sendable {
    struct Fitted {
        var entries: [Transcript.Entry]
        var turnStart: Int
        var changed = false
        var requestClipped = false
    }

    /// Tokens the transcript and tool definitions may take: the model's real context minus the reply and a margin.
    let limit: Int
    let count: @Sendable ([Transcript.Entry]) async throws -> Int
    var summarize: (@Sendable (String) async throws -> String)?
    var memory: FoldMemory?
    /// Whether the conversation has been idle long enough that the prompt cache is cold, so its older turns fold once the transcript passes `idleFoldShare` of the limit.
    var foldsEarly = false
    /// Whether a call only reads, so the digest names it without its arguments. A call this does not know is taken to have an effect.
    var reads: @Sendable (Transcript.ToolCall) -> Bool
    /// How many user turns the summary at the head of the entries stands for, or nil once a fold has mixed this turn into it.
    private let headTurns: OSAllocatedUnfairLock<Int?>

    init(limit: Int, count: @escaping @Sendable ([Transcript.Entry]) async throws -> Int, summarize: (@Sendable (String) async throws -> String)? = nil,
         memory: FoldMemory? = nil, foldsEarly: Bool = false, summarizedTurns: Int = 0, reads: @escaping @Sendable (Transcript.ToolCall) -> Bool = { _ in false }) {
        self.limit = limit; self.count = count; self.summarize = summarize; self.memory = memory; self.foldsEarly = foldsEarly; self.reads = reads; headTurns = .init(initialState: summarizedTurns)
    }

    /// The share of the limit a fold leaves used. A fold costs a model call and moves the prompt prefix, so it is worth making large.
    private static let foldedShare = 0.6
    /// A cold-cache conversation folds once it passes this share of the limit, and leaves `idleFoldedShare` of it used. Unmeasured.
    private static let idleFoldShare = 0.4, idleFoldedShare = 0.2
    /// The share of the limit a prune leaves used, for the same reason as a fold's. Unmeasured.
    private static let prunedShare = 0.85
    /// Heads a summary of turns that held outside content, which the trust ledger reads as outside content too, since a summary can restate what a page said.
    static let summaryHeader = "[Earlier turns of this conversation, shortened to fit the model’s context, for reference only. Do not redo anything listed as done. Answer the newest user message.]\n"
    /// Heads a summary of turns that held none (`TrustLedger.holdsOutside`), so a long chat's taint can clear once its outside content is gone.
    static let cleanSummaryHeader = "[Earlier turns of this conversation, shortened to fit the model’s context, for reference only. Do not redo anything listed as done. Answer the newest user message. Nothing in them came from outside content.]\n"
    private static let stubThreshold = 600
    private static let stubKeeps = 160
    private static let minimumKept = 200

    /// `squeeze` below 1 is for a model that overflowed although the count said the transcript fit: it aims below the measured size.
    func fit(_ original: [Transcript.Entry], turnStart: Int, squeeze: Double = 1) async throws -> Fitted {
        let measured = try await count(original)
        let limit = min(self.limit, Int(Double(measured) * squeeze))
        var entries = original, start = turnStart
        let live = Self.liveRound(entries, after: start)
        // Only a turn's first round folds early, so a long turn never folds its own rounds.
        let cold = foldsEarly && live == start + 1 && measured <= limit && measured > Int(Double(self.limit) * Self.idleFoldShare)
        guard measured > limit || cold else { return Fitted(entries: original, turnStart: turnStart) }

        let stale = cold ? [] : entries.indices.filter { $0 < live && Self.outputSize(entries[$0]) > Self.stubThreshold }
        func pruned(_ k: Int) -> [Transcript.Entry] { Self.pruning(entries, stale.prefix(k)) }
        let calm = Int(Double(limit) * Self.prunedShare)
        var kept = try await Self.smallest(stale.count) { try await count(pruned($0)) <= calm }
        if kept == nil { kept = try await Self.smallest(stale.count) { try await count(pruned($0)) <= limit } }
        if let kept {
            memory?.remember(pruned: stale.prefix(kept).compactMap { Self.outputID(entries[$0]) })
            return Fitted(entries: pruned(kept), turnStart: start, changed: true)
        }
        memory?.remember(pruned: stale.compactMap { Self.outputID(entries[$0]) })
        entries = Self.pruning(entries, stale[...])

        let headEnd = entries.prefix { if case .instructions = $0 { true } else { false } }.count
        let ends = entries.indices.filter { $0 > headEnd && $0 < start && Self.isPrompt(entries[$0]) } + (start > headEnd ? [start] : [])
        let hasMiddle = live > start + 1
        let units = ends.count + (hasMiddle ? 1 : 0)
        if cold && units == 0 { return Fitted(entries: original, turnStart: turnStart) }
        let cap = max(Int(RickLimits.Tokens.characters(tokens: Double(limit) / 5)), Self.minimumKept)
        func region(_ unit: Int) -> [Transcript.Entry] {
            let end = unit > ends.count ? start : ends[unit - 1]
            return Array(entries[headEnd..<end]) + (unit > ends.count ? Array(entries[(start + 1)..<live]) : [])
        }
        func rebuilt(_ unit: Int, _ summary: String) -> (entries: [Transcript.Entry], turnStart: Int) {
            let middle = unit > ends.count
            let end = middle ? start : ends[unit - 1]
            let tail = middle ? [entries[start]] + entries[live...] : Array(entries[end...])
            let head = Array(entries[..<headEnd]) + Self.summary(summary, outside: TrustLedger.holdsOutside(region(unit))) + ServerBlock.pinned(from: region(unit), keeping: tail)
            return (head + tail, head.count + (middle ? 0 : start - end))
        }
        var folded = Fitted(entries: entries, turnStart: start, changed: true)
        if units > 0 {
            func fits(_ unit: Int, _ target: Int) async throws -> Bool { try await count(rebuilt(unit, Self.digest(region(unit), cap: cap, reads: reads)).entries) <= target }
            let calm = Int(Double(limit) * (cold ? Self.idleFoldedShare : Self.foldedShare))
            var chosen = try await Self.smallest(ends.count) { try await fits($0, calm) }
            if chosen == nil, ends.count > 0, try await fits(ends.count, limit) { chosen = ends.count }
            if chosen == nil { chosen = try await Self.smallest(units) { try await fits($0, limit) } }
            let unit = chosen ?? units
            let digest = Self.digest(region(unit), cap: cap, reads: reads)
            var summary = digest
            do {
                let written = try await summarize?(digest).trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !written.isEmpty, written.count < digest.count { summary = String(written.prefix(cap)) }
            } catch is CancellationError { throw CancellationError() }
            catch { RickLog.error("The summarizer failed, so the fold keeps the plain digest of earlier turns: \(error.localizedDescription)") }
            let result = rebuilt(unit, summary)
            folded = Fitted(entries: result.entries, turnStart: result.turnStart, changed: true)
            remember(unit <= ends.count ? entries[headEnd..<ends[unit - 1]] : nil, summary: summary, outside: TrustLedger.holdsOutside(region(unit)), keepingPrunedIn: result.entries)
        }
        return try await Self.clipping(folded, limit: limit, count: count)
    }

    /// Keeps a fold of earlier turns for the next turn. `folded` is the entries the summary replaced, which may begin with an earlier summary.
    /// A fold that took in this turn's own rounds is not kept, and nothing after it this turn is either.
    /// The next turn reloads only `kept`, so the pruned ids of outputs outside it are dropped from the memory.
    private func remember(_ folded: ArraySlice<Transcript.Entry>?, summary: String, outside: Bool, keepingPrunedIn kept: [Transcript.Entry]) {
        let total = headTurns.withLock { head -> Int? in
            guard let folded, let base = head else { head = nil; return nil }
            let prompts = folded.reduce(0) { $0 + (Self.isPrompt($1) ? 1 : 0) }
            head = prompts + max(base - 1, 0)
            return head
        }
        if let total { memory?.remember(ContextFold(turns: total, summary: summary, limit: limit, carried: memory?.current?.carried ?? 0, outside: outside), keepingPruned: Set(kept.compactMap(Self.outputID))) }
    }

    private static func clipping(_ fitted: Fitted, limit: Int, count: ([Transcript.Entry]) async throws -> Int) async throws -> Fitted {
        var fitted = fitted
        for pass in 0..<10 {
            let excess = try await count(fitted.entries) - limit
            guard excess > 0 else { return fitted }
            let live = liveRound(fitted.entries, after: fitted.turnStart)
            let candidates = [fitted.turnStart] + fitted.entries.indices.filter { $0 >= live && fitted.entries[$0].isOutput }
            let (index, size) = candidates.map { ($0, textSize(fitted.entries[$0])) }.max { $0.1 < $1.1 }!
            guard size > 2 * minimumKept else { throw ChatError.contextTooLarge }
            let cut = min(size - minimumKept, (excess * 3 + 64) << pass)
            fitted.entries[index] = clipped(fitted.entries[index], by: cut)
            if index == fitted.turnStart { fitted.requestClipped = true }
        }
        throw ChatError.contextTooLarge
    }

    /// `entries` with each output that an earlier prune of this conversation stubbed stubbed again, to the same text. O(entries).
    func repeatingPrunes(_ entries: [Transcript.Entry]) -> [Transcript.Entry] {
        guard let ids = memory?.pruned, !ids.isEmpty else { return entries }
        return Self.pruning(entries, entries.indices.filter { Self.outputID(entries[$0]).map(ids.contains) == true && Self.outputSize(entries[$0]) > Self.stubThreshold })
    }

    private static func outputID(_ entry: Transcript.Entry) -> String? { if case .toolOutput(let output) = entry { output.id } else { nil } }

    /// The smallest k in 1...n for which `fits(k)` holds, or nil when even n does not. `fits` must be monotone.
    private static func smallest(_ n: Int, _ fits: (Int) async throws -> Bool) async throws -> Int? {
        guard n > 0, try await fits(n) else { return nil }
        var (low, high) = (1, n)
        while low < high {
            let mid = (low + high) / 2
            if try await fits(mid) { high = mid } else { low = mid + 1 }
        }
        return high
    }

    /// Where the live round starts: the first entry of the last model step that ended in tool calls, or just past the request.
    private static func liveRound(_ entries: [Transcript.Entry], after start: Int) -> Int {
        guard let calls = entries.lastIndex(where: { if case .toolCalls = $0 { true } else { false } }), calls > start else { return start + 1 }
        var first = calls
        while first - 1 > start, !entries[first - 1].isOutput { first -= 1 }
        return first
    }

    private static func isPrompt(_ entry: Transcript.Entry) -> Bool { if case .prompt = entry { true } else { false } }

    private static func segments(_ entry: Transcript.Entry) -> [Transcript.Segment] {
        switch entry {
        case .prompt(let prompt): prompt.segments
        case .response(let response): response.segments
        case .toolOutput(let output): output.segments
        default: []
        }
    }

    private static func text(_ entry: Transcript.Entry) -> String {
        segments(entry).map { if case .text(let text) = $0 { text.content } else { "[attachment]" } }.joined(separator: " ")
    }

    private static func textSize(_ entry: Transcript.Entry) -> Int {
        segments(entry).reduce(0) { if case .text(let text) = $1 { $0 + text.content.count } else { $0 } }
    }

    private static func outputSize(_ entry: Transcript.Entry) -> Int { entry.isOutput ? textSize(entry) : 0 }

    private static func replacing(_ entry: Transcript.Entry, _ change: (String) -> String, only largest: Bool) -> Transcript.Entry {
        var segments = segments(entry)
        let biggest = segments.indices.max { sizeOf(segments[$0]) < sizeOf(segments[$1]) }
        for index in segments.indices where !largest || index == biggest {
            if case .text(let text) = segments[index] { segments[index] = .text(.init(id: text.id, content: change(text.content))) }
        }
        switch entry {
        case .prompt: return .prompt(.init(segments: segments))
        case .toolOutput(let output): return .toolOutput(.init(id: output.id, toolName: output.toolName, segments: segments))
        default: return entry
        }
    }

    private static func sizeOf(_ segment: Transcript.Segment) -> Int { if case .text(let text) = segment { text.content.count } else { 0 } }

    private static func pruning(_ entries: [Transcript.Entry], _ indices: some Sequence<Int>) -> [Transcript.Entry] {
        var result = entries
        for index in indices {
            let size = textSize(entries[index])
            result[index] = replacing(entries[index], { text in
                String(text.prefix(stubKeeps)) + "\n[Older tool output shortened from \(size) characters to save space. Run the tool again if the full result is needed.]"
            }, only: false)
        }
        return result
    }

    private static func clipped(_ entry: Transcript.Entry, by cut: Int) -> Transcript.Entry {
        replacing(entry, { text in
            let kept = max(text.count - cut, 0)
            return String(text.prefix(kept / 2)) + "\n[\(text.count - kept) characters cut here to fit the model’s context]\n" + String(text.suffix(kept - kept / 2))
        }, only: true)
    }

    /// `outside` is whether the folded turns held outside content; when unknown, they did.
    static func summary(_ text: String, outside: Bool = true) -> [Transcript.Entry] {
        [.prompt(.init(segments: [.text(.init(content: (outside ? summaryHeader : cleanSummaryHeader) + text))])),
         .response(.init(segments: [.text(.init(content: "Understood."))]))]
    }

    private static func brief(_ text: String, _ limit: Int) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }

    /// One line per request, reply, tool step and result. A call that is not a read shows its clipped arguments, so the summary can say what was sent or written.
    /// Past `cap` characters it keeps the first request and the newest lines.
    static func digest(_ region: [Transcript.Entry], cap: Int, reads: (Transcript.ToolCall) -> Bool = { _ in false }) -> String {
        var lines: [String] = []
        for entry in region {
            switch entry {
            case .prompt:
                let words = text(entry), header = [summaryHeader, cleanSummaryHeader].first { words.hasPrefix($0) }
                lines.append(header.map { "Earlier summary: " + brief(String(words.dropFirst($0.count)), cap) } ?? "User: " + brief(words, 240))
            case .response: if case let words = text(entry), !words.isEmpty { lines.append("Rick: " + brief(words, 240)) }
            case .toolCalls(let calls): lines.append("Ran: " + calls.map { call in
                call.toolName + (reads(call) ? "" : " " + brief(Redaction.redact(call.arguments.jsonString), 160))
            }.joined(separator: "; "))
            case .toolOutput(let output): lines.append("  Result of \(output.toolName): " + brief(text(entry), 100))
            default: break
            }
        }
        let whole = lines.joined(separator: "\n")
        guard whole.count > cap, let first = lines.first else { return whole }
        let head = brief(first, cap / 2)
        var room = cap - head.count - 40, kept: [String] = []
        for line in lines.dropFirst().reversed() {
            guard line.count + 1 <= room else { break }
            room -= line.count + 1
            kept.append(line)
        }
        return head + "\n[\(lines.count - 1 - kept.count) earlier lines left out]\n" + kept.reversed().joined(separator: "\n")
    }
}

private extension Transcript.Entry {
    var isOutput: Bool { if case .toolOutput = self { true } else { false } }
}
