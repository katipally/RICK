import Foundation
import RAgents
import RChat
import RStore

/// A command line split into words and flags. Only the flags below exist, and there is no flag that skips one of Rick's approvals.
struct Args {
    static let switches: Set<String> = ["json", "stream-json", "no-wait", "unattended", "last", "allow", "deny", "follow", "help", "no-launch", "approve-only", "all", "remind"]
    static let valued: Set<String> = ["since", "limit", "budget", "model", "agent", "cwd", "every", "at", "days", "zone", "once", "missed", "watch", "when", "ahead", "query", "for", "key", "key-id", "team-id", "bundle-id", "out", "protocol", "client-id", "client-secret", "session", "where", "notify", "minutes", "tokens", "retries", "retry-delay", "park", "lead"]

    var words: [String] = []
    var flags: Set<String> = []
    var values: [String: String] = [:]

    struct Invalid: Error { let message: String }

    init() {}

    init(_ arguments: [String]) throws {
        var rest = arguments[...]
        while let word = rest.popFirst() {
            switch word {
            case "-h": flags.insert("help")
            case "-n": values["limit"] = try Self.value(of: "-n", &rest)
            case "-": words.append(word)
            case "--": words.append(word); words += rest; rest = []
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

    /// `--for 90m`: a whole number of seconds with s, m or h, or bare seconds.
    func seconds(_ key: String) throws -> Int? {
        guard let text = values[key] else { return nil }
        let unit = ["s": 1, "m": 60, "h": 3600][String(text.suffix(1))]
        guard let amount = Int(unit == nil ? text : String(text.dropLast())), amount >= 1 else { throw Invalid(message: "--\(key) takes a length like 90m, 2h or 3600.") }
        return amount * (unit ?? 1)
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

    /// `--model apple|pcc|PROVIDER[:ID]`. It names the model for this run only and never grants consent: a provider the person has not agreed to fails the run.
    func model() throws -> String? {
        guard let text = values["model"] else { return nil }
        guard ModelArgument(text) != nil else { throw Invalid(message: ModelArgument.usage) }
        return text
    }

    /// `--agent claude|codex`: the CLI that does the whole task instead of Rick's model.
    func agent() throws -> String? {
        guard let text = values["agent"] else { return nil }
        guard AgentKind(rawValue: text) != nil else { throw Invalid(message: "--agent takes claude or codex.") }
        return text
    }

    /// `--cwd FOLDER` for an agent, as an absolute path; the current folder when not given. Continuing a `--session` without `--cwd` uses the folder that session worked in.
    func folder() throws -> String? {
        guard values["agent"] != nil else {
            guard values["cwd"] == nil else { throw Invalid(message: "--cwd goes with --agent.") }
            return nil
        }
        guard values["cwd"] != nil || values["session"] == nil else { return nil }
        let path = ((values["cwd"] ?? FileManager.default.currentDirectoryPath) as NSString).expandingTildeInPath
        return ((path.hasPrefix("/") ? path : FileManager.default.currentDirectoryPath + "/" + path) as NSString).standardizingPath
    }

    /// The routine a `rick routines add` line describes. `NAME` and the prompt are words; the schedule is one of --every, --at (with --days) or --once, and --watch or --when adds a code check.
    /// With --remind the line sets a reminder instead: `NAME` is its words, the rest an optional note, and nothing runs, so there is no check.
    func routine(name: String, prompt: String) throws -> RoutineDraft {
        let zone = values["zone"]
        if let zone, TimeZone(identifier: zone) == nil { throw Invalid(message: "--zone takes a name such as Europe/Berlin.") }
        let timeZone = zone.flatMap(TimeZone.init(identifier:)) ?? .autoupdatingCurrent
        let schedules = try [values["every"].map(RoutineSchedule.interval), values["at"].map { try RoutineSchedule.daily(at: $0, days: values["days"]) }, values["once"].map { try Self.moment($0, in: timeZone) }].compactMap { $0 }
        guard schedules.count == 1 else { throw Invalid(message: "Give one schedule: --every 30m, --at 08:00 [--days weekdays], or --once 2026-12-24T09:00.") }
        guard values["days"] == nil || values["at"] != nil else { throw Invalid(message: "--days goes with --at.") }
        let missed = try values["missed"].map { text -> MissedPolicy in
            guard let policy = MissedPolicy(rawValue: text) else { throw Invalid(message: "--missed takes run (once, on return) or skip.") }
            return policy
        }
        let remind = flags.contains("remind")
        let check = try check()
        guard !remind || check == nil else { throw Invalid(message: "--remind sets a reminder, which runs nothing, so it takes no --watch or --when.") }
        let options = try routineOptions()
        guard !remind || options == RoutineOptions() else { throw Invalid(message: "--remind sets a reminder, which runs nothing, so it takes no --where, --notify, --model, --minutes, --tokens, --retries or --park.") }
        return RoutineDraft(name: name, prompt: prompt, schedule: schedules[0], zone: zone, missed: missed ?? .run, check: check, action: remind ? .remind : .prompt, options: options)
    }

    /// `--where mac|anywhere`, `--notify always|worth-it|silent`, `--minutes N`, `--tokens N`, `--model PROVIDER:ID`, `--retries N [--retry-delay 5m]` and `--park 4h`: how a routine runs.
    private func routineOptions() throws -> RoutineOptions {
        var options = RoutineOptions()
        if let place = values["where"] {
            guard ["mac", "anywhere"].contains(place) else { throw Invalid(message: "--where takes mac or anywhere.") }
            options.location = place == "mac" ? .needsMac : .anyDevice
        }
        if let notify = values["notify"] {
            guard let policy = ["always": RoutineNotify.always, "worth-it": .worthIt, "silent": .silent][notify] else { throw Invalid(message: "--notify takes always, worth-it or silent.") }
            options.notify = policy
        }
        options.minutes = try number("minutes")
        options.tokens = try number("tokens")
        options.model = try model()
        options.retries = try number("retries") ?? 0
        if let delay = try seconds("retry-delay") { options.retryBackoff = delay }
        if let park = try seconds("park") { options.parkMinutes = max(park / 60, 1) }
        do { try options.validate() } catch let error as RoutineError { throw Invalid(message: error.message) }
        return options
    }

    /// `--watch FILE`, or `--when calendar-changes [--ahead HOURS]`, `--when calendar-lead --lead MINUTES [--query WORDS]`, `--when mail-changes|messages-changes [--query WORDS]` or `--when task-finished`: the code check that decides whether a routine runs the model.
    private func check() throws -> RoutineCheck? {
        guard values["watch"] == nil || values["when"] == nil else { throw Invalid(message: "Give one condition: --watch FILE or --when calendar-changes|calendar-lead|mail-changes|messages-changes|task-finished.") }
        guard values["ahead"] == nil || values["when"] == "calendar-changes" else { throw Invalid(message: "--ahead goes with --when calendar-changes.") }
        guard values["lead"] == nil || values["when"] == "calendar-lead" else { throw Invalid(message: "--lead goes with --when calendar-lead.") }
        guard values["query"] == nil || ["mail-changes", "messages-changes", "calendar-lead"].contains(values["when"]) else { throw Invalid(message: "--query goes with --when mail-changes, messages-changes or calendar-lead.") }
        if let file = values["watch"] {
            let path = (file as NSString).expandingTildeInPath
            return .fileChanged(path: ((path.hasPrefix("/") ? path : FileManager.default.currentDirectoryPath + "/" + path) as NSString).standardizingPath)
        }
        switch values["when"] {
        case nil: return nil
        case "calendar-changes": return .calendarChanged(hours: try number("ahead") ?? RoutineCheck.defaultLookAhead)
        case "calendar-lead":
            guard let minutes = try number("lead") else { throw Invalid(message: "--when calendar-lead needs --lead MINUTES, how long before an event it runs.") }
            return .calendarLead(minutes: minutes, query: values["query"])
        case "mail-changes": return .mailChanged(query: values["query"])
        case "messages-changes": return .messagesChanged(query: values["query"])
        case "task-finished": return .taskFinished
        default: throw Invalid(message: "--when takes calendar-changes, calendar-lead, mail-changes, messages-changes or task-finished.")
        }
    }

    /// A full ISO 8601 time, or a local `2026-12-24T09:00` in `zone`.
    private static func moment(_ text: String, in zone: TimeZone) throws -> RoutineSchedule {
        if let date = try? Date(text, strategy: .iso8601) { return .once(date) }
        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US_POSIX"); local.timeZone = zone; local.dateFormat = "yyyy-MM-dd'T'HH:mm"
        guard let date = local.date(from: text) else { throw Invalid(message: "--once takes a time such as 2026-12-24T09:00.") }
        return .once(date)
    }

    func number(_ key: String) throws -> Int? {
        guard let text = values[key] else { return nil }
        guard let value = Int(text), value >= 0 else { throw Invalid(message: "--\(key) needs a whole number.") }
        return value
    }
}
