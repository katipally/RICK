import Foundation
import RHome

/// A standing yes for one tool action, narrower than "Always allow": it can be limited to a place, it ends, and it covers only requests no riskier than the one it was given on.
/// It never covers an ask-every-time request, and Sentinel's checks on where a request goes still run on top.
public struct ApprovalGrant: Codable, Sendable, Equatable, Identifiable {
    public enum Lifetime: Codable, Sendable, Equatable {
        case once
        /// Ends with the task, and in any case after `taskLimit`.
        case thisTask
        case thisRoutine(String)
        case until(Date)
        case always

        /// When a time-limited grant ends.
        public var end: Date? { if case .until(let date) = self { date } else { nil } }
    }

    /// A chat's tasks are not all closed by the engine, so a task grant also lapses on its own.
    public static let taskLimit: TimeInterval = 24 * 3_600
    public static let hour: TimeInterval = 3_600

    public var tool: String
    public var action: String
    /// Absolute folders or files. A request's scope inside one is covered.
    public var paths: [String] = []
    /// Domains. A request's scope on one, or on a subdomain, is covered.
    public var domains: [String] = []
    /// Addresses, compared without case.
    public var recipients: [String] = []
    /// The classified risk of the request it was given on. A later request is covered only when its own classified risk is no higher, so allowing `ls` never covers `rm`.
    public var ceiling: Risk
    public var lifetime: Lifetime
    public var createdAt: Date
    /// Where it came from: `card`, `blocked` or `creation`.
    public var source: String

    public var id: String { ([key] + paths + domains + recipients).joined(separator: "|") }
    public var key: String { "\(tool).\(action)" }
    public var isScoped: Bool { !(paths.isEmpty && domains.isEmpty && recipients.isEmpty) }

    public init(tool: String, action: String, paths: [String] = [], domains: [String] = [], recipients: [String] = [], ceiling: Risk = .reversibleWrite, lifetime: Lifetime, createdAt: Date = .now, source: String) {
        self.tool = tool; self.action = action; self.paths = paths; self.domains = domains; self.recipients = recipients
        self.ceiling = ceiling; self.lifetime = lifetime; self.createdAt = createdAt; self.source = source
    }

    /// A grant for what `request` asked, limited to its scope. Nil when the request can never be granted.
    public init?(for request: ApprovalRequest, lifetime: Lifetime, source: String, now: Date = .now) {
        guard request.isGrantable else { return nil }
        self.init(tool: request.tool, action: request.action, ceiling: request.badge, lifetime: lifetime, createdAt: now, source: source)
        guard let scope = request.scope, !scope.isEmpty else { return }
        if scope.hasPrefix("/") || scope.hasPrefix("~") { paths = [Self.normalized(scope)] }
        else if scope.contains("@") { recipients = [scope.lowercased()] }
        else if let host = Sentinel.host(of: scope) { domains = [host] }
        else { recipients = [scope.lowercased()] }
    }

    /// Grants saved before ceilings existed have none and read as `reversibleWrite`: they keep covering harmless work and never a high-stakes request.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tool = try c.decode(String.self, forKey: .tool); action = try c.decode(String.self, forKey: .action)
        paths = try c.decodeIfPresent([String].self, forKey: .paths) ?? []
        domains = try c.decodeIfPresent([String].self, forKey: .domains) ?? []
        recipients = try c.decodeIfPresent([String].self, forKey: .recipients) ?? []
        ceiling = try c.decodeIfPresent(Risk.self, forKey: .ceiling) ?? .reversibleWrite
        lifetime = try c.decode(Lifetime.self, forKey: .lifetime); createdAt = try c.decode(Date.self, forKey: .createdAt); source = try c.decode(String.self, forKey: .source)
    }

    public func isLive(at now: Date) -> Bool {
        switch lifetime {
        case .once: false
        case .thisTask: now.timeIntervalSince(createdAt) < Self.taskLimit
        case .thisRoutine, .always: true
        case .until(let end): end > now
        }
    }

    /// Whether this grant lets `request` through, ignoring lifetime. O(entries).
    public func covers(_ request: ApprovalRequest) -> Bool {
        guard request.isGrantable, request.tool == tool, request.action == action, request.badge <= ceiling else { return false }
        guard isScoped else { return true }
        guard let scope = request.scope, !scope.isEmpty else { return false }
        let path = Self.normalized(scope)
        if paths.contains(where: { path == $0 || path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }) { return true }
        if recipients.contains(where: { $0.caseInsensitiveCompare(scope) == .orderedSame }) { return true }
        guard let host = Sentinel.host(of: scope) else { return false }
        return domains.contains { Sentinel.covers($0, host) }
    }

    private static func normalized(_ path: String) -> String { ((path as NSString).expandingTildeInPath as NSString).standardizingPath }

    /// What the grant allows, for a chip or a card: `Click in browser on example.com`.
    public var title: String {
        let what = Self.plainName(tool: tool, action: action)
        let places = paths + domains + recipients
        return places.isEmpty ? what : what + " on " + places.joined(separator: ", ")
    }

    /// A permission in words a person reads: `Quit apps`, not `Apps quit`.
    public static func plainName(tool: String, action: String) -> String {
        switch (tool, action) {
        case ("shell", "run"): return String(localized: "Run shell commands")
        case ("shell", "agent"): return String(localized: "Run commands for a coding agent")
        case ("computer", "app"): return String(localized: "Control an app")
        case ("computer", "act"): return String(localized: "Click and type in apps")
        case (_, ""): return tool == "mcp" ? "MCP" : tool.capitalized
        default:
            let noun = switch tool { case "browse": "in browser"; case "computer": "with computer use"; case "mcp": "MCP tool"; default: tool }
            return action.prefix(1).uppercased() + action.dropFirst() + " " + noun
        }
    }
}

extension ApprovalRequest {
    /// Only a request that Settings does not insist on asking about can be granted beyond once.
    public var isGrantable: Bool { !askEveryTime }

    /// The answers beyond allow once that this request accepts, in the order a card lists them. A surface offers these and `Approver.answer` holds an answer to them.
    public var scopes: [ApprovalDecision] {
        guard isGrantable else { return [] }
        return ((parentTaskID ?? taskID) == nil ? [] : [.allowTask]) + (routineID == nil ? [] : [.allowRoutine]) + [.allowHour, .alwaysAllow]
    }
}

/// What an unattended run asked for and was declined, with the grant that would have let it through.
public struct BlockedGrant: Sendable, Equatable {
    public var summary: String
    public var grant: ApprovalGrant
}
