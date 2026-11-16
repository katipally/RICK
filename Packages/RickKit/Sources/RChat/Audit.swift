import CryptoKit
import Foundation
import RHome

/// One row of the audit log. A gated action writes `decided` before it runs and `finished` after, so a crash in between still leaves the decision on record.
public struct AuditEntry: Codable, Sendable, Equatable {
    public enum Phase: String, Codable, Sendable { case decided, finished }
    public enum Decision: String, Codable, Sendable {
        /// Allowed by policy or by a surface.
        case allowed
        case denied
        /// Nobody answered in time.
        case timedOut
        /// Blocked by the hardline list or by a read-only turn.
        case refused
    }
    public var at: Date
    public var phase: Phase
    public var taskID: TaskID?
    public var caller: String
    public var tool: String
    public var action: String
    public var risk: Risk
    /// All of what the user was shown, with credential lines redacted.
    public var summary: String
    /// SHA-256 of the redacted request, so two identical requests match without the text being kept.
    public var argsDigest: String
    public var decision: Decision
    public var decidedBy: String
    /// `finished` rows only: `ok` or `error: ...`.
    public var result: String?
    public var outward: Bool
    /// `finished` rows only: the `decided` row this one closes.
    public var ref: Int64?
    /// The undo journal entry that can reverse this action, when there is one.
    public var undo: String?

    public init(at: Date, phase: Phase, taskID: TaskID?, caller: String, tool: String, action: String, risk: Risk, summary: String, argsDigest: String,
                decision: Decision, decidedBy: String, result: String?, outward: Bool, ref: Int64?, undo: String?) {
        self.at = at; self.phase = phase; self.taskID = taskID; self.caller = caller; self.tool = tool; self.action = action; self.risk = risk
        self.summary = summary; self.argsDigest = argsDigest; self.decision = decision; self.decidedBy = decidedBy; self.result = result
        self.outward = outward; self.ref = ref; self.undo = undo
    }
}

public struct AuditRecord: Sendable, Equatable {
    public let seq: Int64
    public let entry: AuditEntry
    public init(seq: Int64, entry: AuditEntry) { self.seq = seq; self.entry = entry }
}

public struct AuditVerification: Sendable, Equatable {
    public let rows: Int
    /// The first row whose content or link does not match, or nil when the chain holds from the start of the check.
    public let brokenAt: Int64?
    public let reason: String?
    public var isIntact: Bool { brokenAt == nil }
    public init(rows: Int, brokenAt: Int64?, reason: String?) { self.rows = rows; self.brokenAt = brokenAt; self.reason = reason }
}

/// Append-only, hash-chained storage. `append` must throw rather than drop a row: callers fail closed on it.
public protocol AuditLogging: Sendable {
    @discardableResult func append(_ entry: AuditEntry) async throws -> Int64
}

public enum Redaction {
    /// Lines that look like a credential are replaced whole, so a key pasted into a command or a typed field never reaches the log.
    public static func redact(_ text: String, mask: String = "[redacted]") -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { SecretGuard.looksSecret(String($0)) ? mask : String($0) }.joined(separator: "\n")
    }

    /// What the model reads in place of a line the saved history withheld, so it does not take its own earlier answer for invented.
    public static let hidden = "[hidden from saved history: looked like a secret]"

    public static func digest(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
}
