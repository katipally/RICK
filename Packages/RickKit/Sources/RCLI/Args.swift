import Foundation
import RAgents
import RChat

/// A command line split into words and flags. Only the flags below exist, and there is no flag that skips an approval.
struct Args {
    static let switches: Set<String> = ["json", "stream-json", "no-wait", "unattended", "last", "allow", "deny", "follow", "help", "no-launch", "approve-only"]
    static let valued: Set<String> = ["since", "limit", "budget", "model", "agent", "cwd"]

    var words: [String] = []
    var flags: Set<String> = []
    var values: [String: String] = [:]

    struct Invalid: Error { let message: String }

    init(_ arguments: [String]) throws {
        var rest = arguments[...]
        while let word = rest.popFirst() {
            switch word {
            case "-h": flags.insert("help")
            case "-n": values["limit"] = try Self.value(of: "-n", &rest)
            case "-", "--": words.append(word)
            case _ where word.hasPrefix("--"):
                let name = String(word.dropFirst(2)), parts = name.split(separator: "=", maxSplits: 1).map(String.init)
                if Self.switches.contains(name) { flags.insert(name) }
                else if let key = parts.first, Self.valued.contains(key) { values[key] = parts.count == 2 ? parts[1] : try Self.value(of: word, &rest) }
                else { throw Invalid(message: "Unknown option \(word).") }
            default: words.append(word)
            }
        }
    }

    private static func value(of flag: String, _ rest: inout ArraySlice<String>) throws -> String {
        guard let value = rest.popFirst() else { throw Invalid(message: "\(flag) needs a value.") }
        return value
    }

    /// `--budget turns=N,tools=N,tokens=N,time=5m` laid over the default budget. Time takes s, m or h, and bare numbers are seconds.
    func budget() throws -> TurnBudget? {
        guard let text = values["budget"] else { return nil }
        var budget = TurnBudget.standard
        let bad = Invalid(message: "--budget takes turns=N,tools=N,tokens=N,time=5m with whole numbers of at least 1.")
        let parts = text.split(separator: ",")
        guard !parts.isEmpty else { throw bad }
        for part in parts {
            let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { throw bad }
            let unit = pair[0] == "time" ? ["s": 1, "m": 60, "h": 3600][String(pair[1].suffix(1))] : nil
            guard let amount = Int(unit == nil ? pair[1] : String(pair[1].dropLast())), (1...1_000_000_000).contains(amount) else { throw bad }
            switch pair[0] {
            case "turns": budget.rounds = amount
            case "tools": budget.toolCalls = amount
            case "tokens": budget.outputTokens = amount
            case "time": budget.wallClock = .seconds(amount * (unit ?? 1))
            default: throw Invalid(message: "--budget has no limit named \(pair[0]). Use turns, tools, tokens or time.")
            }
        }
        return budget
    }

    /// `--model auto|local|pcc|anthropic[:ID]|google[:ID]`. It picks a route, never grants consent: a provider the person has not agreed to is still skipped, with a notice.
    func model() throws -> String? {
        guard let text = values["model"] else { return nil }
        guard ModelArgument(text) != nil else { throw Invalid(message: "--model takes auto, local, pcc, anthropic[:ID] or google[:ID].") }
        return text
    }

    /// `--agent claude|codex`: the CLI that does the whole task instead of Rick's model.
    func agent() throws -> String? {
        guard let text = values["agent"] else { return nil }
        guard AgentKind(rawValue: text) != nil else { throw Invalid(message: "--agent takes claude or codex.") }
        return text
    }

    /// `--cwd FOLDER` for an agent, as an absolute path; the current folder when not given.
    func folder() throws -> String? {
        guard values["agent"] != nil else {
            guard values["cwd"] == nil else { throw Invalid(message: "--cwd goes with --agent.") }
            return nil
        }
        let path = ((values["cwd"] ?? FileManager.default.currentDirectoryPath) as NSString).expandingTildeInPath
        return ((path.hasPrefix("/") ? path : FileManager.default.currentDirectoryPath + "/" + path) as NSString).standardizingPath
    }

    func number(_ key: String) throws -> Int? {
        guard let text = values[key] else { return nil }
        guard let value = Int(text), value >= 0 else { throw Invalid(message: "--\(key) needs a whole number.") }
        return value
    }
}
