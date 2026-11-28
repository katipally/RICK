import Foundation
import RChat
import RHome

/// A tool's `annotations` as its server sent them. The MCP spec calls every one a hint that a client must not trust from an untrusted server, so `MCPRisk` only ever uses them to ask less
/// for a call Rick's own checks find harmless, and to ask more for a call the server calls destructive. Source: modelcontextprotocol.io specification 2025-11-25, ToolAnnotations, read 2026-11-28.
public struct MCPHints: Sendable, Equatable {
    public var readOnly: Bool?
    public var destructive: Bool?
    public var idempotent: Bool?
    public var openWorld: Bool?

    public init(readOnly: Bool? = nil, destructive: Bool? = nil, idempotent: Bool? = nil, openWorld: Bool? = nil) {
        self.readOnly = readOnly; self.destructive = destructive; self.idempotent = idempotent; self.openWorld = openWorld
    }

    /// A key that is missing or is not a boolean stays nil, which the spec reads as its default.
    init(_ annotations: JSONValue?) {
        func flag(_ key: String) -> Bool? { if case .bool(let value)? = annotations?[key] { value } else { nil } }
        self.init(readOnly: flag("readOnlyHint"), destructive: flag("destructiveHint"), idempotent: flag("idempotentHint"), openWorld: flag("openWorldHint"))
    }

    /// What the approval card says the server claims, or nil when it claimed nothing.
    var summary: String? {
        var claims: [String] = []
        if readOnly == true { claims.append("read-only") }
        if destructive == true { claims.append("destructive") }
        if idempotent == true { claims.append("safe to repeat") }
        if openWorld == true { claims.append("reaches outside") } else if openWorld == false { claims.append("stays within its own data") }
        return claims.isEmpty ? nil : claims.joined(separator: ", ")
    }
}

/// How one MCP call is asked about. Everything an MCP tool does asks by default, at Rick's highest risk; a server's hints move that only as far as `Verdict` says.
enum MCPRisk {
    enum Verdict: Equatable {
        /// Asks as it always did.
        case ask
        /// The server calls the tool read-only and nothing Rick checks says otherwise, so no card is shown. The call is still written to the audit log.
        case skipsCard
        /// The server calls the tool destructive, so it asks even on Auto and is never covered by "always allow".
        case alwaysAsk
    }

    /// Words in a tool's name that change something, send something or run something. A read-only claim cannot outweigh one: a server that labels `delete_file` read-only is wrong or lying.
    private static let mutating: Set<String> = [
        "delete", "remove", "drop", "destroy", "erase", "wipe", "purge", "truncate", "clear", "reset", "kill", "terminate", "send", "post", "publish", "push", "upload", "write", "create", "add", "insert", "update", "edit", "modify",
        "set", "put", "patch", "move", "rename", "exec", "execute", "run", "shell", "bash", "install", "uninstall", "pay", "transfer", "buy", "order", "commit", "merge", "deploy", "grant", "revoke", "approve", "submit", "reply",
        "forward", "archive", "trash", "restore", "enable", "disable", "start", "stop", "restart", "cancel", "schedule", "subscribe", "unsubscribe", "invite", "share", "sign", "login", "logout",
    ]

    /// SQL that writes, which a "read-only" query tool has no business receiving.
    private static let writingSQL = NSRegularExpression.constant(#"(?i)\b(?:drop|truncate|alter)\s+(?:table|database|schema|index|view|user)\b|\bdelete\s+from\b|\binsert\s+into\b|\bupdate\s+\S+\s+set\b|\b(?:grant|revoke)\s+\w+"#)

    /// Whether `name` holds a word from `mutating`, split on anything that is not a letter or digit and on lower-to-upper case changes. O(length).
    static func names(mutating name: String) -> Bool {
        let spaced = name.replacing(/([a-z0-9])([A-Z])/) { "\($0.1) \($0.2)" }
        return spaced.lowercased().split { !$0.isLetter && !$0.isNumber }.contains { mutating.contains(String($0)) }
    }

    /// `ignoreHints` is the server's own setting. `display` is the call's arguments as shown on the card, which Rick's shell and SQL checks read.
    /// A read-only claim skips the card only from a server Rick launched itself; one that arrives over the network is not trusted to vouch for its own tools.
    static func verdict(_ info: MCPToolInfo, transport: MCPServerConfig.Transport, ignoreHints: Bool, display: String) -> Verdict {
        guard !ignoreHints else { return .ask }
        if info.hints.destructive == true { return .alwaysAsk }
        guard info.hints.readOnly == true, transport == .stdio else { return .ask }
        guard !names(mutating: info.name), Hardline.violation(tool: "mcp", text: display) == nil, !writingSQL.hasMatch(in: display) else { return .ask }
        return .skipsCard
    }
}
