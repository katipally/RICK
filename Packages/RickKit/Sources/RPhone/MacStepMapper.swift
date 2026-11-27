import Foundation
import RChat
import RCore

/// One step of a Mac task as the phone sees it.
struct MacStepRow: Sendable, Equatable {
    var n: Int
    var kind: MacStepView.Kind
    var title: String
    var detail: String?
    var status: MacStepView.Status
    var ms: Int?
    var at: Date
}

/// What one engine event does to a task's projection. Everything else the engine says is not synced.
struct MacStepChange: Sendable, Equatable {
    var steps: [MacStepRow] = []
    var progress: String?
    var needsInput = false
    /// The first step of a task and an approval reach the phone without waiting for the coalescing window.
    var immediate = false
}

/// The engine's events for one task as `MacStep` rows (D3). Pure: no clock, no storage. O(1) per event.
struct MacStepMapper: Sendable {
    static let detailCap = 200
    /// A tool result can be megabytes; only its head is read for secrets and kept.
    private static let redactWindow = 4_000
    private var created = 0
    private var overflow = 0
    private var open: [String: MacStepRow] = [:]
    private var overflowRow: MacStepRow?

    /// Steps made so far, the overflow summary included.
    var count: Int { created + (overflowRow == nil ? 0 : 1) }

    /// Picks up where a restarted relay left off: the steps already written stay numbered as they were.
    init(resumingAt created: Int = 0) { self.created = min(created, WorkLimits.maxStepsPerTask) }

    mutating func apply(_ event: RickEvent, at: Date) -> MacStepChange {
        switch event {
        case let .toolStarted(name, _, id, argument):
            let title = Self.clip(ToolLabel.title(name: name, argument: argument ?? ""), WorkLimits.titleMax)
            return add(kind: .tool, title: title, status: .running, key: id ?? name, at: at)
        case let .toolFinished(name, id, status, result, ms):
            return finish(key: id ?? name, status: Self.status(status), detail: result.map { Self.clip(Redaction.redact(String($0.prefix(Self.redactWindow))), Self.detailCap) }, ms: ms)
        case let .checkpoint(text), let .notice(text):
            let line = Redaction.redact(text)
            var change = add(kind: .notice, title: Self.clip(line, WorkLimits.titleMax), status: .ok, key: nil, at: at)
            change.progress = Self.clip(line, WorkLimits.progressMax)
            return change
        case let .approvalRequested(id, tool, _, _, _, _):
            var change = add(kind: .approval, title: "Needs your OK: \(tool)", status: .running, key: "approval-" + id, at: at)
            change.immediate = true
            return change
        case let .approvalResolved(id, decision, _):
            return finish(key: "approval-" + id, status: decision == .deny ? .refused : .ok, detail: nil, ms: nil)
        case let .question(_, text, _):
            return MacStepChange(progress: Self.clip(BackgroundSummary.askedMarker + Redaction.redact(text), WorkLimits.progressMax), needsInput: true, immediate: true)
        default:
            return MacStepChange()
        }
    }

    private mutating func add(kind: MacStepView.Kind, title: String, status: MacStepView.Status, key: String?, at: Date) -> MacStepChange {
        if created >= WorkLimits.maxStepsPerTask {
            overflow += 1
            let row = MacStepRow(n: WorkLimits.maxStepsPerTask + 1, kind: .notice, title: "\(overflow) more steps", status: .ok, at: overflowRow?.at ?? at)
            overflowRow = row
            return MacStepChange(steps: [row])
        }
        created += 1
        let row = MacStepRow(n: created, kind: kind, title: title, status: status, at: at)
        if let key { open[key] = row }
        return MacStepChange(steps: [row], immediate: created == 1)
    }

    private mutating func finish(key: String, status: MacStepView.Status, detail: String?, ms: Int?) -> MacStepChange {
        guard var row = open.removeValue(forKey: key) else { return MacStepChange() }
        row.status = status
        row.detail = detail
        row.ms = ms
        return MacStepChange(steps: [row])
    }

    private static func status(_ status: ToolStep.Status?) -> MacStepView.Status {
        switch status {
        case .denied: .refused
        case .failed, .cancelled: .failed
        case .done, .running, nil: .ok
        }
    }

    /// Cuts on a character boundary, never inside a grapheme.
    static func clip(_ text: String, _ limit: Int) -> String { text.count > limit ? String(text.prefix(limit)) : text }
}
