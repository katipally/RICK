import Foundation
import FoundationModels
import RChat
import RMCP
import RToolsCore

extension CapabilityCatalog {
    private enum Need { case access(Access), app(String), command(String) }

    /// What a built-in tool depends on outside Rick. A tool not listed has nothing to check.
    private static let needs: [String: [Need]] = [
        "calendar": [.access(.calendar)], "reminders": [.access(.reminders)], "contacts": [.access(.contacts)],
        "mail": [.app("com.apple.mail")], "messages": [.app("com.apple.MobileSMS")], "shortcuts": [.command("shortcuts")],
    ].merging(DriverToolNames.all.map { ($0, [.access(.accessibility)]) }) { first, _ in first }

    /// Plain words a request uses for a tool that its name and description do not hold, so a tool search reaches it from "what meetings do I have tomorrow".
    private static let synonyms: [String: [String]] = [
        "calendar": ["meeting", "event", "schedule", "appointment", "agenda", "tomorrow", "today"],
        "reminders": ["remind", "todo", "deadline", "checklist"],
        "system": ["volume", "mute", "louder", "quieter", "brightness", "dark mode", "light mode", "appearance", "pause", "play", "music", "song", "track", "do not disturb", "focus", "lock", "sleep", "display"],
        "schedule": ["timer", "alarm", "alert", "routine", "recurring", "every", "later"],
        "task": ["claude", "codex", "background", "delegate", "crew", "helper", "long"],
        "files": ["file", "folder", "pdf", "document", "move", "find", "copy", "rename", "archive"],
        "web": ["search", "look up", "news", "weather", "website", "internet", "online"],
        "mail": ["email", "inbox", "send"],
        "messages": ["imessage", "sms", "send", "message"],
        "contacts": ["person", "phone", "number", "address"],
        "shell": ["terminal", "command", "script", "run"],
        "clipboard": ["copy", "paste", "copied"],
        "browse": ["chrome", "page", "website", "tab"],
        "apps": ["open", "launch", "quit", "application"],
        "notify": ["notification", "alert"],
        "memory": ["memory", "note", "save", "preference", "remember", "forget", "remember what", "what do you know about me", "look up memory"],
        "personal": ["who is", "my friend", "my history", "browsed", "visited", "websites", "messages from", "text", "texted", "emailed", "read", "article", "history", "browser", "yesterday", "emailed", "where was i", "steps", "sleep", "workout", "habit", "people i", "places i"],
        "meeting_search": ["meeting", "call", "transcript", "discussed", "said in", "action items", "standup", "decide", "decided"],
        "settings": ["setting", "preference", "turn on", "turn off", "enable", "disable", "toggle", "switch", "quiet hours", "notifications", "retention", "voice", "volume of rick", "change how you", "spoken progress", "front context", "always allow"],
        "models": ["model", "switch model", "provider", "thinking", "reasoning", "effort", "claude", "gpt", "gemini", "local model", "private cloud"],
        "connections": ["mcp", "server", "skill", "source", "connection", "integration", "connect", "disconnect", "app command"],
        "memory_edit": ["memory", "memories", "forget everything", "list memories", "correct a memory", "change a memory", "undo memory", "revise"],
        "meetings": ["meeting", "action item", "action items", "delete meeting", "transcript", "mark done"],
        "goals": ["goal", "goals", "make this a goal", "milestone", "target", "check in", "progress", "objective", "habit"],
        "chat_search": ["past chat", "earlier chat", "talked", "you said", "last time", "conversation history"],
        "brief": ["my day", "agenda", "schedule today", "morning brief", "evening brief", "what is on today", "loose ends"],
        "board": ["show", "panel", "card", "draft", "reply", "rewrite", "insert", "image", "clear", "remove", "hide", "erase", "close", "dismiss"]
    ].merging(DriverToolNames.all.subtracting(DriverToolNames.core).map { ($0, ["click", "type", "enter", "field", "menu", "button", "window", "app", "screen", "visible"]) }) { first, _ in first }

    /// The catalog for one turn. Without a `snapshot` nothing has been probed, so tools count as ready, as they did before probes existed;
    /// with one, a tool is ready only when what it needs was seen to work, and is never called missing on the strength of a probe that did not finish.
    public init(tools: [any Tool], skills: [RickSkill], servers: [String: MCPDependencyStatus], snapshot: ProbeSnapshot?, commands: [KnownCommand] = KnownCommand.standard, appCLIs: [Capability] = []) {
        let probed = Set(commands.map(\.name))
        var entries = tools.map { tool in
            Capability(kind: .tool, name: tool.name, summary: tool.description, keywords: Self.synonyms[tool.name] ?? [], status: snapshot.map { Self.status(of: Self.needs[tool.name] ?? [], $0, probed: probed) } ?? .ready)
        }
        entries += skills.map { skill in
            let broken = skill.mcp.map(\.server).filter { servers[$0].map { $0 != .connected && $0 != .configured } ?? true }
            return Capability(kind: .skill, name: skill.name, summary: MCPText.line(skill.description, limit: 1_024),
                              status: broken.isEmpty ? .ready : .needsSetup("needs the MCP server \(broken.joined(separator: ", "))"))
        }
        entries += servers.sorted { $0.key < $1.key }.map { name, status in
            let state: Capability.Status = switch status {
            case .connected, .configured: .ready
            case .disabled: .unavailable("turned off in Settings")
            case .missing: .unavailable("not in mcp.json")
            case .error(let why): .unavailable(String(why.prefix(120)))
            }
            return Capability(kind: .mcp, name: name, summary: "MCP server. find connects it, then search for its tools.", status: state)
        }
        if let snapshot {
            entries += snapshot.apps.map { app in
                Capability(kind: .app, name: app.name, summary: "Installed app \(app.bundleID). Open it with the apps tool or work in it with computer use.", keywords: [app.bundleID])
            }
            entries += commands.map { command in
                guard let found = snapshot.commands[command.name] else {
                    return Capability(kind: .cli, name: command.name, summary: command.summary,
                                      status: .unavailable(snapshot.unfinished.contains("commands") ? "not checked yet" : "not installed"))
                }
                return Capability(kind: .cli, name: command.name, summary: command.summary + (found.version.map { " (\($0))" } ?? "") + ". Run it with the shell tool.")
            }
        }
        self.init(entries + appCLIs)
    }

    private static func status(of needs: [Need], _ snapshot: ProbeSnapshot, probed: Set<String>) -> Capability.Status {
        for need in needs {
            switch need {
            case .access(let access):
                if snapshot.grants[access] == .denied { return .needsSetup("\(access.label) access is off in System Settings, Privacy and Security") }
            case .app(let id):
                if !snapshot.apps.contains(where: { $0.bundleID == id }), !snapshot.appsTruncated, !snapshot.unfinished.contains("apps") { return .unavailable("the app is not installed") }
            case .command(let name):
                if probed.contains(name), snapshot.commands[name] == nil, !snapshot.unfinished.contains("commands") { return .unavailable("\(name) is not installed") }
            }
        }
        return .ready
    }
}

extension CapabilityCatalog {
    /// The turn context's pointer to skills that fit `words`, or "" for none. A skill fits when a word of its name is in the message and it ranks among the best matches.
    /// Rick is the app's own name, so it would match `about-rick` on every message and is not read as a topic.
    /// A skill whose line already sits in `index`, the system prompt's skill list, is left out: the model has its description, and a name-word match alone is a weak reason to repeat it.
    /// A names-only index (small window) has no such line, so the hint stays the one place a description appears.
    public static func skillHint(for words: String, skills: [RickSkill], servers: [String: MCPDependencyStatus], index: String) -> String {
        let topic = words.replacingOccurrences(of: #"\brick\b"#, with: " ", options: [.regularExpression, .caseInsensitive])
        let asked = terms(in: topic)
        let fitting = CapabilityCatalog(tools: [], skills: skills, servers: servers, snapshot: nil).search(topic, kinds: [.skill], limit: 8).matches
            .filter { !asked.isDisjoint(with: Self.words(in: $0.name)) && !index.contains("\n\($0.name): ") }.prefix(3)
        return fitting.isEmpty ? "" : "Skills that may help (read full instructions with read_skill):\n" + fitting.map { "\($0.name): \(String($0.summary.prefix(140)))" }.joined(separator: "\n")
    }
}
