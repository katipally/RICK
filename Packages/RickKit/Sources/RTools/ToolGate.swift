import Foundation
import os
import RChat

/// One per turn. Every tool call goes through `run`: it is traced, approved when it
/// changes something, and counted. Failures come back as short results so the model can
/// recover; only cancellation propagates.
public final class ToolGate: Sendable {
    static let callLimit = 24
    let approver: Approver
    let trace: ToolTrace
    let results: ResultBudget
    /// Refuses every call that would ask the user, because those are exactly the calls that change something.
    let readOnly: Bool
    private let calls = OSAllocatedUnfairLock(initialState: 0)

    public init(approver: Approver, trace: ToolTrace, results: ResultBudget = .fallback, readOnly: Bool = false) {
        self.approver = approver; self.trace = trace; self.results = results; self.readOnly = readOnly
    }

    /// One page of text: the usual page, or less in a small context, leaving room for the paging hint.
    var window: Int { window(after: "") }

    /// `window` less a heading such as the file path, which the model also pays for.
    func window(after heading: String) -> Int { max(min(Page.characters, results.characters - 200) - heading.count, 200) }

    typealias Ask = (summary: String, risk: ApprovalRequest.Risk)

    /// `ask` returns what to show the user, or nil when this call only reads. `scope`, read after `ask`, limits what "always allow" covers.
    func run(_ tool: String, _ action: String, _ detail: String = "",
             ask: () async throws -> Ask? = { nil },
             scope: () -> String? = { nil },
             isolation: isolated (any Actor)? = #isolation,
             _ body: () async throws -> String) async throws -> String {
        do {
            return try await trace.run(tool, [action, detail].filter { !$0.isEmpty }.joined(separator: " "), summary: { $0 }) {
                try Task.checkCancellation()
                guard calls.withLock({ $0 += 1; return $0 }) <= Self.callLimit else {
                    throw ChatError.invalidRequest("Tool call limit for this turn reached. Summarize progress for the user.")
                }
                if let ask = try await ask() {
                    if readOnly { throw ChatError.invalidRequest("The user asked for no changes this turn, so nothing was changed. Describe the change in chat instead.") }
                    try await approver.authorize(ApprovalRequest(tool: tool, action: action, summary: ask.summary, risk: ask.risk, scope: scope()))
                }
                return results.cap(try await body())
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return Page.clip(error.localizedDescription, 400)
        }
    }
}

enum Page {
    static let characters = 6000

    /// One window of `text`, with a hint when more follows.
    static func text(_ text: String, offset: Int?, limit: Int = characters) -> String {
        let start = max(offset ?? 0, 0)
        guard start < text.count else { return text.isEmpty ? "(empty)" : "(no more text; length \(text.count))" }
        let from = text.index(text.startIndex, offsetBy: start)
        let to = text.index(from, offsetBy: limit, limitedBy: text.endIndex) ?? text.endIndex
        let rest = text.distance(from: to, to: text.endIndex)
        let window = String(text[from..<to])
        return rest > 0 ? window + "\n[more available: \(rest) characters left. Call again with offset=\(start + window.count)]" : window
    }

    /// One window of lines, each bounded, with a hint when more follows.
    static func lines(_ lines: [String], offset: Int?, size: Int = 40, empty: String = "No results.", limit: Int = characters) -> String {
        guard !lines.isEmpty else { return empty }
        let start = max(offset ?? 0, 0)
        guard start < lines.count else { return "No more results (total \(lines.count))." }
        // Stops at the character limit, and the hint resumes after the last line shown, so no line is skipped.
        var rows: [String] = []
        var used = 0
        for line in lines[start..<min(start + size, lines.count)] {
            let row = line.count > 240 ? String(line.prefix(240)) + "…" : line
            if !rows.isEmpty, used + row.count + 1 > limit { break }
            rows.append(row); used += row.count + 1
        }
        let end = start + rows.count
        let body = rows.joined(separator: "\n")
        return end < lines.count ? body + "\n[showing \(start + 1)-\(end) of \(lines.count). More available: call again with offset=\(end)]" : body
    }

    static func clip(_ text: String, _ limit: Int) -> String { text.count > limit ? String(text.prefix(limit)) + "…" : text }
}

extension String {
    var nonEmpty: String? { let trimmed = trimmingCharacters(in: .whitespacesAndNewlines); return trimmed.isEmpty ? nil : trimmed }
}

extension Optional where Wrapped == String {
    var nonEmpty: String? { self?.nonEmpty }
}
