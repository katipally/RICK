import CryptoKit
import Foundation
import RChat
import RHome

public struct RoutineFileIssue: Codable, Sendable, Equatable {
    public var line: Int?
    public var message: String
    public init(line: Int?, message: String) { self.line = line; self.message = message }
}

/// Every problem a file has, so one pass fixes them all.
public struct RoutineFileFailure: Error, Sendable, Equatable, LocalizedError {
    public var issues: [RoutineFileIssue]
    public init(issues: [RoutineFileIssue]) { self.issues = issues }
    public var message: String { issues.map { ($0.line.map { "line \($0): " } ?? "") + $0.message }.joined(separator: " ") }
    public var errorDescription: String? { message }
}

/// A heartbeat's own settings: how often it ticks, when it may, and the tasks it takes turns on.
public struct HeartbeatSpec: Codable, Sendable, Equatable {
    public struct Task: Codable, Sendable, Equatable {
        public var name: String
        /// Seconds.
        public var every: Int
        public var prompt: String
        public init(name: String, every: Int, prompt: String) { self.name = name; self.every = every; self.prompt = prompt }
    }

    public static let defaultEvery = 30 * 60, minimumEvery = 5 * 60, maximumEvery = 7 * 86_400
    public static let defaultMinutes = 5, defaultTokens = 50_000, defaultPark = 60
    /// Seconds.
    public var every: Int
    /// Minutes after midnight. `activeFrom` after `activeTo` wraps midnight.
    public var activeFrom: Int?
    public var activeTo: Int?
    public var tasks: [Task]

    public init(every: Int = HeartbeatSpec.defaultEvery, activeFrom: Int? = nil, activeTo: Int? = nil, tasks: [Task] = []) {
        self.every = every; self.activeFrom = activeFrom; self.activeTo = activeTo; self.tasks = tasks
    }

    /// Whether a tick at `minute` after midnight (local) is inside the active window. No window means always.
    public func isActive(minute: Int) -> Bool {
        guard let from = activeFrom, let to = activeTo else { return true }
        return from <= to ? (from..<to).contains(minute) : minute >= from || minute < to
    }

    public var isEmpty: Bool { tasks.isEmpty }
}

/// What a person sees of a routine file, ready to show and sent to the phone, so no screen parses a file.
public struct RoutineFileSummary: Codable, Sendable, Equatable {
    public struct StepLine: Codable, Sendable, Equatable {
        public var id: String
        /// `tool`, `run`, `llm` or `approval`.
        public var kind: String
        public var line: String
        public init(id: String, kind: String, line: String) { self.id = id; self.kind = kind; self.line = line }
    }

    public var kind: RoutineFile.Kind
    public var fileName: String
    public var displayPath: String
    public var scheduleText: String
    public var triggerText: String?
    public var missedText: String
    public var promptPreview: String
    public var steps: [StepLine]
    public var allow: [String]
    public var shellCount: Int
    public var limits: [String]
    /// `inbox, every 30 minutes`.
    public var heartbeatTasks: [String]
    public var issues: [RoutineFileIssue]
    public var needsApproval: Bool
    public var isBroken: Bool { !issues.isEmpty }

    public init(kind: RoutineFile.Kind = .routine, fileName: String = "", displayPath: String = "", scheduleText: String = "", triggerText: String? = nil, missedText: String = "", promptPreview: String = "",
                steps: [StepLine] = [], allow: [String] = [], shellCount: Int = 0, limits: [String] = [], heartbeatTasks: [String] = [], issues: [RoutineFileIssue] = [], needsApproval: Bool = false) {
        self.kind = kind; self.fileName = fileName; self.displayPath = displayPath; self.scheduleText = scheduleText; self.triggerText = triggerText; self.missedText = missedText
        self.promptPreview = promptPreview; self.steps = steps; self.allow = allow; self.shellCount = shellCount; self.limits = limits; self.heartbeatTasks = heartbeatTasks
        self.issues = issues; self.needsApproval = needsApproval
    }

    /// What a file that cannot be read shows: its name and what is wrong.
    public static func broken(kind: RoutineFile.Kind, fileName: String, issues: [RoutineFileIssue]) -> RoutineFileSummary {
        RoutineFileSummary(kind: kind, fileName: fileName, displayPath: RoutineFile.displayPath(kind: kind, fileName: fileName), issues: issues)
    }
}

/// The part of a routine row that comes from its file.
public struct RoutineFileRef: Codable, Sendable, Equatable {
    /// Relative to `RickHome.root`.
    public var path: String
    public var hash: String
    public var summary: RoutineFileSummary
    public var proposalPending: Bool
    public var proposalError: String?
    public init(path: String, hash: String, summary: RoutineFileSummary, proposalPending: Bool = false, proposalError: String? = nil) {
        self.path = path; self.hash = hash; self.summary = summary; self.proposalPending = proposalPending; self.proposalError = proposalError
    }
}

extension Routine {
    /// A prompt routine Rick made for itself, such as a goal's work routine, a habit or a skill demo: a row with no file, or one marked `options.managed`, shown read-only.
    public var isManaged: Bool { options.managed || (action == .prompt && taskID == nil && file == nil) }
}

enum FileHash {
    /// Lowercase hex SHA-256.
    static func of(_ data: some DataProtocol) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}

/// A routine as its file says it: settings between two `---` lines, then the prompt. `parse` reads one, `render` writes the canonical form, and neither loses anything the other keeps.
public struct RoutineFile: Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case routine, heartbeat }

    public static let maxBytes = 65_536, maxSteps = 20
    static let maxName = 80, maxAllow = 5, maxTasks = 20, maxEnv = 32
    static let routineKeys = ["id", "name", "schedule", "zone", "missed", "trigger", "where", "notify", "minutes", "tokens", "model", "retries", "retry_delay", "park", "goal", "allow", "steps"]
    static let heartbeatKeys = ["every", "active", "zone", "notify", "minutes", "tokens", "park", "wake", "tasks"]
    static let forbiddenTools: Set<String> = ["shell", "schedule", "settings", "models", "connections", "task", "agents", "memory_edit"]
    /// What a routine without a schedule of its own waits between checks of its trigger.
    static let triggerPoll = 300

    public var kind: Kind
    public var id: String?
    public var name: String
    public var schedule: RoutineSchedule
    public var zone: String?
    public var missed: MissedPolicy
    public var check: RoutineCheck?
    public var options: RoutineOptions
    public var allow: [String]
    public var steps: [RoutineStep]
    public var body: String
    public var heartbeat: HeartbeatSpec?
    /// The file's name, `morning-brief.md`.
    public var fileName: String
    /// The exact source.
    public private(set) var text: String
    /// Lowercase hex SHA-256 of the source bytes. Any change to the file changes it.
    public private(set) var hash: String

    /// Lowercase hex SHA-256 of the shell steps and the allow list alone. What a person approves is these and nothing else, so editing the prompt, the schedule or the name keeps the approval, and a changed command or allowance asks again.
    public var approvalHash: String {
        struct Capability: Encodable { var steps: [RoutineStep]; var allow: [String] }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return FileHash.of((try? encoder.encode(Capability(steps: steps, allow: allow.sorted()))) ?? Data())
    }

    public var shellCommands: [String] { steps.compactMap { if case .run(let command, _, _, _, _) = $0.action { command } else { nil } } }
    public var hasShell: Bool { steps.contains { if case .run = $0.action { true } else { false } } }

    /// A heartbeat file with no tasks and nothing in its body but headings has nothing to check, so no run is started for it.
    public var isEmptyHeartbeat: Bool {
        kind == .heartbeat && (heartbeat?.isEmpty ?? true) && body.split(separator: "\n").allSatisfy { $0.trimmingCharacters(in: .whitespaces).isEmpty || $0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
    }

    public var draft: RoutineDraft { RoutineDraft(name: name, prompt: body, schedule: schedule, zone: zone, missed: missed, check: check, options: options) }

    fileprivate init(kind: Kind, fileName: String, id: String?, name: String, schedule: RoutineSchedule, zone: String?, missed: MissedPolicy, check: RoutineCheck?, options: RoutineOptions,
                 allow: [String], steps: [RoutineStep], body: String, heartbeat: HeartbeatSpec?, text: String = "") {
        self.kind = kind; self.fileName = fileName; self.id = id; self.name = name; self.schedule = schedule; self.zone = zone; self.missed = missed; self.check = check; self.options = options
        self.allow = allow; self.steps = steps; self.body = body; self.heartbeat = heartbeat; self.text = text; hash = FileHash.of(Data(text.utf8))
    }

    static func displayPath(kind: Kind, fileName: String) -> String { kind == .heartbeat ? "~/.rick/HEARTBEAT.md" : "~/.rick/routines/\(fileName)" }

    /// `Morning brief` becomes `morning-brief`: lowercase letters, digits and hyphens, at most 48 characters.
    static func slug(_ name: String) -> String {
        var out = ""
        for character in name.lowercased() where out.count < 48 {
            if character.isASCII, character.isLetter || character.isNumber { out.append(character) } else if out.last != "-", !out.isEmpty { out.append("-") }
        }
        let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? "routine" : trimmed
    }

    /// A new routine's file for a draft, as the command line and the migration write it. O(length of the draft).
    public static func make(from draft: RoutineDraft, id: String?) -> RoutineFile {
        let name = String(draft.name.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces).prefix(maxName))
        var file = RoutineFile(kind: .routine, fileName: slug(name) + ".md", id: id, name: name, schedule: draft.schedule, zone: draft.zone, missed: draft.missed, check: draft.check, options: draft.options,
                               allow: [], steps: [], body: draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines), heartbeat: nil)
        file.seal()
        return file
    }

    /// What a new, empty routine file holds, for the person to fill in.
    public static func starter(name: String) -> RoutineFile {
        make(from: RoutineDraft(name: name, prompt: String(localized: "Describe what Rick should do each time this runs.", bundle: .module, comment: "Placeholder prompt in a new routine file"),
                                schedule: .daily(hour: 9, minute: 0, weekdays: [])), id: nil)
    }

    private mutating func seal() {
        text = render()
        hash = FileHash.of(Data(text.utf8))
    }

    // MARK: reading

    /// Reads a file, reporting every problem with its line. The file name only names the routine when the file gives no `name`. Strict: an unknown key is an error that lists the valid ones.
    /// O(bytes): the settings are read in one pass, and each check looks at its own key.
    public static func parse(_ text: String, fileName: String, kind: Kind = .routine) -> Result<RoutineFile, RoutineFileFailure> {
        func failed(_ line: Int?, _ message: String) -> Result<RoutineFile, RoutineFileFailure> { .failure(RoutineFileFailure(issues: [RoutineFileIssue(line: line, message: message)])) }
        guard text.utf8.count <= maxBytes else { return failed(nil, "A routine file takes at most 64 KB.") }
        let lines = text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }
        func isRule(_ line: Substring) -> Bool {
            var line = line.drop { $0 == "\u{FEFF}" }
            while line.last?.isWhitespace == true { line.removeLast() }
            return line == "---"
        }
        var front: [Substring] = [], rest = text
        if let first = lines.first, isRule(first) {
            guard let close = lines.indices.dropFirst().first(where: { isRule(lines[$0]) }) else { return failed(1, "The settings never end. Close them with a second --- line.") }
            front = Array(lines[1..<close])
            rest = lines[(close + 1)...].joined(separator: "\n")
        } else if kind == .routine {
            return failed(1, "A routine file starts with a --- line, then its settings, then another --- line, then the prompt.")
        }
        let document: MiniYAML.Document
        do { document = try MiniYAML.parse(front.joined(separator: "\n"), firstLine: 2) }
        catch let error as MiniYAML.Failure { return failed(error.line, error.message) }
        catch { return failed(nil, error.localizedDescription) }
        guard case .object(let map) = document.value else { return failed(2, "The settings are `key: value` lines.") }
        var loader = Loader(document: document)
        let body = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        let file = kind == .heartbeat ? loader.heartbeat(map, body: body, fileName: fileName) : loader.routine(map, body: body, fileName: fileName)
        guard loader.issues.isEmpty, var file else { return .failure(RoutineFileFailure(issues: loader.issues.sorted { ($0.line ?? 0) < ($1.line ?? 0) })) }
        file.text = text
        file.hash = FileHash.of(Data(text.utf8))
        return .success(file)
    }

    // MARK: summary

    public func summary(zone: TimeZone, locale: Locale, now: Date, needsApproval: Bool) -> RoutineFileSummary {
        let zone = self.zone.flatMap(TimeZone.init(identifier:)) ?? zone
        var when = schedule.summary(in: zone, locale: locale)
        if let heartbeat, let from = heartbeat.activeFrom, let to = heartbeat.activeTo {
            let clock = { (minute: Int) in String(format: "%02d:%02d", minute / 60, minute % 60) }
            when += ", " + String(localized: "\(clock(from)) to \(clock(to))", bundle: .module, comment: "Heartbeat active hours after its interval; the arguments are two clock times")
        }
        if let id = self.zone { when += " (\(id))" }
        let wait = Duration.seconds(options.parkMinutes * 60).formatted(.units(allowed: [.days, .hours, .minutes], width: .wide))
        var limits = [options.location == .needsMac ? String(localized: "Runs on your Mac", bundle: .module, comment: "Routine limit line") : String(localized: "Runs on any device", bundle: .module, comment: "Routine limit line")]
        switch options.notify {
        case .always: limits.append(String(localized: "Tells you every time", bundle: .module, comment: "Routine limit line"))
        case .worthIt: limits.append(String(localized: "Tells you only when it matters", bundle: .module, comment: "Routine limit line"))
        case .silent: limits.append(String(localized: "Never tells you", bundle: .module, comment: "Routine limit line"))
        }
        if let minutes = options.minutes { limits.append(String(localized: "Up to \(minutes) minutes", bundle: .module, comment: "Routine limit line")) }
        if let tokens = options.tokens { limits.append(String(localized: "Up to \(tokens.formatted()) tokens", bundle: .module, comment: "Routine limit line")) }
        if options.retries > 0 { limits.append(String(localized: "Retries \(options.retries) times", bundle: .module, comment: "Routine limit line")) }
        if kind == .heartbeat || options.parkMinutes != RoutineOptions.defaultPark || steps.contains(where: { $0.kind == "approval" }) { limits.append(String(localized: "Waits \(wait) for an answer", bundle: .module, comment: "Routine limit line; the argument is a length of time")) }
        if let model = options.model { limits.append(String(localized: "Model: \(model)", bundle: .module, comment: "Routine limit line; the argument is a model name")) }
        if let goal = options.goalID { limits.append(String(localized: "Goal: \(goal)", bundle: .module, comment: "Routine limit line; the argument is a goal id")) }
        return RoutineFileSummary(kind: kind, fileName: fileName, displayPath: Self.displayPath(kind: kind, fileName: fileName), scheduleText: when, triggerText: check?.summary,
                                  missedText: missed == .run ? String(localized: "If missed, runs once when Rick is back", bundle: .module, comment: "Routine missed-run line") : String(localized: "If missed, waits for the next time", bundle: .module, comment: "Routine missed-run line"),
                                  promptPreview: body.clipped(characters: 400), steps: steps.map(stepLine), allow: allow, shellCount: shellCommands.count, limits: limits,
                                  heartbeatTasks: heartbeat?.tasks.map { "\($0.name), " + RoutineSchedule.every(seconds: $0.every).summary(in: zone, locale: locale).lowercased() } ?? [],
                                  issues: [], needsApproval: needsApproval)
    }

    private func stepLine(_ step: RoutineStep) -> RoutineFileSummary.StepLine {
        let line: String
        switch step.action {
        case .run(let command, _, _, _, _):
            let first = String(command.split(separator: "\n").first ?? "").clipped(characters: 80)
            line = String(localized: "Run shell: \(first)", bundle: .module, comment: "Routine step line; the argument is a shell command")
        case .llm(_, _, let schema, _):
            line = schema == nil ? String(localized: "Ask the model", bundle: .module, comment: "Routine step line") : String(localized: "Ask the model for JSON", bundle: .module, comment: "Routine step line")
        case .approval: line = String(localized: "Ask you to approve", bundle: .module, comment: "Routine step line")
        case .tool(let name, let args):
            let tool = ([name] + (args["action"]?.string.map { [$0] } ?? [])).joined(separator: " ")
            line = String(localized: "Tool: \(tool)", bundle: .module, comment: "Routine step line; the argument is a tool and its action")
        }
        return RoutineFileSummary.StepLine(id: step.id, kind: step.kind, line: line)
    }

    // MARK: writing

    /// The canonical text: keys in a fixed order, defaults left out, the prompt last. Reading it gives this file back. O(size).
    public func render() -> String {
        var out = ["---"]
        func put(_ key: String, _ value: String) { out += Yaml.entry(key, value) }
        func put(_ key: String, number: Int) { out.append("\(key): \(number)") }
        let zoneValue = zone.flatMap(TimeZone.init(identifier:))
        switch kind {
        case .routine:
            if let id { put("id", id) }
            put("name", name)
            if !(check != nil && schedule == .every(seconds: Self.triggerPoll)) { put("schedule", schedule.text(in: zoneValue)) }
            if let zone { put("zone", zone) }
            if missed != .run { put("missed", missed.rawValue) }
            if let check { out += Self.triggerLines(check) }
            if options.location == .anyDevice { put("where", "anywhere") }
            if options.notify != .always { put("notify", options.notify == .worthIt ? "worth-it" : "silent") }
            if let minutes = options.minutes { put("minutes", number: minutes) }
            if let tokens = options.tokens { put("tokens", number: tokens) }
            if let model = options.model { put("model", model) }
            if options.retries > 0 { put("retries", number: options.retries) }
            if options.retryBackoff != RoutineOptions.defaultBackoff { put("retry_delay", RoutineSchedule.durationText(options.retryBackoff)) }
            if options.parkMinutes != RoutineOptions.defaultPark { put("park", RoutineSchedule.durationText(options.parkMinutes * 60)) }
            if let goal = options.goalID { put("goal", goal) }
            if !allow.isEmpty { out.append("allow:"); out += allow.map { "  - " + Yaml.scalar($0) } }
            if !steps.isEmpty { out.append("steps:"); out += steps.flatMap { Self.stepLines($0, park: options.parkMinutes * 60) } }
        case .heartbeat:
            let spec = heartbeat ?? HeartbeatSpec()
            if spec.every != HeartbeatSpec.defaultEvery { put("every", RoutineSchedule.durationText(spec.every)) }
            if let from = spec.activeFrom, let to = spec.activeTo { put("active", String(format: "%02d:%02d-%02d:%02d", from / 60, from % 60, to / 60, to % 60)) }
            if let zone { put("zone", zone) }
            if options.notify != .worthIt { put("notify", options.notify == .always ? "always" : "silent") }
            if options.minutes != HeartbeatSpec.defaultMinutes, let minutes = options.minutes { put("minutes", number: minutes) }
            if options.tokens != HeartbeatSpec.defaultTokens, let tokens = options.tokens { put("tokens", number: tokens) }
            if options.parkMinutes != HeartbeatSpec.defaultPark { put("park", RoutineSchedule.durationText(options.parkMinutes * 60)) }
            if !options.wake { out.append("wake: false") }
            if !spec.tasks.isEmpty {
                out.append("tasks:")
                for task in spec.tasks {
                    out += Yaml.entry("name", task.name).enumerated().map { ($0.offset == 0 ? "  - " : "    ") + $0.element }
                    out += Yaml.entry("every", RoutineSchedule.durationText(task.every)).map { "    " + $0 }
                    out += Yaml.entry("prompt", task.prompt).map { "    " + $0 }
                }
            }
        }
        out.append("---")
        return out.joined(separator: "\n") + "\n" + (body.isEmpty ? "" : body + "\n")
    }

    private static func triggerLines(_ check: RoutineCheck) -> [String] {
        var pairs: [(String, String)]
        switch check {
        case .fileChanged(let path): pairs = [("on", "file-changed"), ("path", Self.tilde(path))]
        case .calendarChanged(let hours): pairs = [("on", "calendar-changed")] + (hours == RoutineCheck.defaultLookAhead ? [] : [("hours", "\(hours)")])
        case .taskFinished: pairs = [("on", "task-finished")]
        case .mailChanged(let query): pairs = [("on", "mail-changed")] + (query.map { [("query", $0)] } ?? [])
        case .messagesChanged(let query): pairs = [("on", "messages-changed")] + (query.map { [("query", $0)] } ?? [])
        case .calendarLead(let minutes, let query): pairs = [("on", "calendar-lead"), ("minutes", "\(minutes)")] + (query.map { [("query", $0)] } ?? [])
        }
        return ["trigger:"] + pairs.flatMap { ["hours", "minutes"].contains($0.0) ? ["  \($0.0): \($0.1)"] : Yaml.entry($0.0, $0.1).map { "  " + $0 } }
    }

    private static func stepLines(_ step: RoutineStep, park: Int) -> [String] {
        var entries: [[String]] = [Yaml.entry("id", step.id)]
        switch step.action {
        case .tool(let name, let args):
            entries.append(Yaml.entry("tool", name))
            if args != .object([:]) { entries.append(["args: " + args.canonical]) }
        case .run(let command, let cwd, let env, let stdin, let parseJSON):
            entries.append(Yaml.entry("run", command))
            if let cwd { entries.append(Yaml.entry("cwd", cwd)) }
            if !env.isEmpty { entries.append(["env:"] + env.keys.sorted().flatMap { key in Yaml.entry(key, env[key]!.source).map { "  " + $0 } }) }
            if let stdin { entries.append(Yaml.entry("stdin", stdin.source)) }
            if parseJSON { entries.append(["parse: json"]) }
        case .llm(let prompt, let input, let schema, let maxTokens):
            entries.append(Yaml.entry("llm", prompt))
            if let input { entries.append([input.string.map { "input: " + Yaml.scalar($0) } ?? "input: " + input.canonical]) }
            if let schema { entries.append(["schema: " + schema.canonical]) }
            if maxTokens != RoutineStep.defaultLLMTokens { entries.append(["max_tokens: \(maxTokens)"]) }
        case .approval(let message, let preview, let declineStops):
            entries.append(Yaml.entry("approval", message.source))
            if let preview { entries.append(Yaml.entry("preview", preview.source)) }
            if !declineStops { entries.append(["on_decline: continue"]) }
        }
        if let when = step.when { entries.append(Yaml.entry("when", when.source)) }
        if step.timeout != RoutineStep.defaultTimeout(of: step.kind, park: park) { entries.append(["timeout: " + RoutineSchedule.durationText(step.timeout)]) }
        if step.continuesOnError { entries.append(["on_error: continue"]) }
        if step.maxOutput != RoutineStep.defaultMaxOutput { entries.append(["max_output: \(step.maxOutput)"]) }
        if step.reports { entries.append(["report: true"]) }
        return entries.flatMap { $0 }.enumerated().map { ($0.offset == 0 ? "  - " : "    ") + $0.element }
    }

    static func tilde(_ path: String) -> String {
        #if os(macOS)
        (path as NSString).abbreviatingWithTildeInPath
        #else
        path
        #endif
    }
}

/// Text as it is written in a routine file.
enum Yaml {
    /// `key: value` as lines. Text with line breaks becomes a block scalar when that reads back the same.
    static func entry(_ key: String, _ value: String) -> [String] {
        let lines = value.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let keeps = value.hasSuffix("\n")
        guard lines.count > 1, !value.hasPrefix(" "), !value.hasPrefix("\n"), !value.hasSuffix("\n\n"), !lines.contains(where: { $0.last == " " || $0.last == "\t" || $0.last == "\r" }) else { return ["\(key): \(scalar(value))"] }
        return ["\(key): |\(keeps ? "" : "-")"] + (keeps ? lines.dropLast() : lines[...]).map { $0.isEmpty ? "" : "  " + $0 }
    }

    /// Plain when it reads back as the same text, otherwise double-quoted.
    static func scalar(_ value: String) -> String {
        let special = "-?[]{},#&*!|>'\"%@`"
        let plain = value.first.map { !special.contains($0) && !$0.isWhitespace } ?? false
            && value == value.trimmingCharacters(in: .whitespaces) && !value.contains(": ") && !value.contains(" #") && !value.hasSuffix(":") && !value.contains(where: { $0.isNewline || $0 == "\t" })
            && (try? MiniYAML.Scalar.plain(Substring(value), line: 0)) == .string(value)
        return plain ? value : JSONValue.string(value).canonical
    }
}

// MARK: loading

private struct Loader {
    let document: MiniYAML.Document
    var issues: [RoutineFileIssue] = []

    static func join(_ base: String, _ key: String) -> String { base.isEmpty ? key : base + "." + key }

    /// Reports at the nearest enclosing node that has a line, so a key inside a one-line `{...}` still points somewhere.
    mutating func report(_ path: String, _ message: String) {
        var at = path
        while document.lines[at] == nil, let cut = at.lastIndex(where: { $0 == "." || $0 == "[" }) { at = String(at[..<cut]) }
        issues.append(RoutineFileIssue(line: document.lines[at], message: message))
    }

    mutating func keys(_ map: [String: JSONValue], at base: String, allowed: [String]) {
        for key in map.keys.sorted() where !allowed.contains(key) { report(Self.join(base, key), "Unknown key `\(key)`. Valid keys: \(allowed.joined(separator: ", ")).") }
    }

    /// The value at `key`, nil when absent. A key with no value is reported.
    mutating func value(_ map: [String: JSONValue], _ key: String, _ base: String) -> JSONValue? {
        guard let value = map[key] else { return nil }
        if case .null = value { report(Self.join(base, key), "`\(key)` has no value."); return nil }
        return value
    }

    mutating func string(_ map: [String: JSONValue], _ key: String, _ base: String, maxCharacters: Int? = nil, oneLine: Bool = true) -> String? {
        guard let value = value(map, key, base) else { return nil }
        let path = Self.join(base, key)
        switch value {
        case .string, .number, .bool: break
        default: report(path, "`\(key)` takes text."); return nil
        }
        let text = value.stepText
        if oneLine, text.contains(where: \.isNewline) { report(path, "`\(key)` takes one line."); return nil }
        if let maxCharacters, !text.fits(characters: maxCharacters) { report(path, "`\(key)` takes at most \(maxCharacters) characters."); return nil }
        return text
    }

    mutating func int(_ map: [String: JSONValue], _ key: String, _ base: String, _ range: ClosedRange<Int>) -> Int? {
        guard let value = value(map, key, base) else { return nil }
        guard let number = value.int, range.contains(number) else { report(Self.join(base, key), "`\(key)` takes a whole number from \(range.lowerBound) to \(range.upperBound)."); return nil }
        return number
    }

    mutating func bool(_ map: [String: JSONValue], _ key: String, _ base: String) -> Bool? {
        guard let value = value(map, key, base) else { return nil }
        guard case .bool(let flag) = value else { report(Self.join(base, key), "`\(key)` takes true or false."); return nil }
        return flag
    }

    /// A length such as `90s`, `30m`, `2h` or `1d`, in seconds, within `range`.
    mutating func seconds(_ map: [String: JSONValue], _ key: String, _ base: String, _ range: ClosedRange<Int>) -> Int? {
        guard let value = value(map, key, base) else { return nil }
        guard let text = value.string, let seconds = RoutineSchedule.duration(text), range.contains(seconds) else {
            report(Self.join(base, key), "`\(key)` takes a length from \(RoutineSchedule.durationText(range.lowerBound)) to \(RoutineSchedule.durationText(range.upperBound)), written like 90s, 30m, 2h or 1d.")
            return nil
        }
        return seconds
    }

    mutating func choice(_ map: [String: JSONValue], _ key: String, _ base: String, _ words: [String]) -> String? {
        guard let value = value(map, key, base) else { return nil }
        guard let word = value.string, words.contains(word) else { report(Self.join(base, key), "`\(key)` takes \(words.joined(separator: " or "))."); return nil }
        return word
    }

    mutating func object(_ map: [String: JSONValue], _ key: String, _ base: String) -> [String: JSONValue]? {
        guard let value = value(map, key, base) else { return nil }
        guard let fields = value.object else { report(Self.join(base, key), "`\(key)` takes `name: value` lines."); return nil }
        return fields
    }

    mutating func list(_ map: [String: JSONValue], _ key: String, _ base: String) -> [JSONValue]? {
        guard let value = value(map, key, base) else { return nil }
        guard let items = value.array else { report(Self.join(base, key), "`\(key)` takes a list, one `- item` per line."); return nil }
        return items
    }

    // MARK: shared settings

    /// `zone`, `notify`, `minutes`, `tokens` and `park`, which a routine and a heartbeat spell alike.
    mutating func common(_ map: [String: JSONValue], notify: RoutineNotify, minutes: Int?, tokens: Int?, park: Int) -> (zone: String?, options: RoutineOptions) {
        var options = RoutineOptions(notify: notify, tokens: tokens, minutes: minutes, parkMinutes: park)
        var zone: String?
        if let name = string(map, "zone", "") {
            if TimeZone(identifier: name) == nil { report("zone", "`\(name)` is not a time zone name such as Europe/Berlin.") } else { zone = name }
        }
        if let word = choice(map, "notify", "", ["always", "worth-it", "silent"]) { options.notify = word == "always" ? .always : word == "silent" ? .silent : .worthIt }
        if let value = int(map, "minutes", "", 1...RoutineOptions.maxMinutes) { options.minutes = value }
        if let value = int(map, "tokens", "", RoutineOptions.minTokens...RoutineOptions.maxTokens) { options.tokens = value }
        if let value = seconds(map, "park", "", RoutineOptions.minPark * 60...RoutineOptions.maxPark * 60) { options.parkMinutes = (value + 59) / 60 }
        return (zone, options)
    }

    // MARK: routine

    mutating func routine(_ map: [String: JSONValue], body: String, fileName: String) -> RoutineFile? {
        keys(map, at: "", allowed: RoutineFile.routineKeys)
        let (zone, shared) = common(map, notify: .always, minutes: nil, tokens: nil, park: RoutineOptions.defaultPark)
        var options = shared
        var id = string(map, "id", "")
        if let found = id, found.wholeMatch(of: /r_[0-9a-f]{8}/) == nil { report("id", "`id` is `r_` and 8 lowercase hex digits, such as r_3fa91c2e."); id = nil }
        let stem = fileName.hasSuffix(".md") ? String(fileName.dropLast(3)) : fileName
        let name = string(map, "name", "", maxCharacters: RoutineFile.maxName) ?? stem.split(whereSeparator: { "-_ ".contains($0) }).map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        if name.trimmingCharacters(in: .whitespaces).isEmpty { report("name", "`name` takes 1 to \(RoutineFile.maxName) characters.") }
        let check = trigger(map)
        var schedule: RoutineSchedule?
        if let text = string(map, "schedule", "") {
            do { schedule = try RoutineSchedule.parse(text, zone: zone.flatMap(TimeZone.init(identifier:)) ?? .autoupdatingCurrent) } catch { report("schedule", (error as? RoutineError)?.message ?? error.localizedDescription) }
        } else if map["schedule"] == nil, check == nil {
            report("", "A routine needs a `schedule`, or a `trigger` to check on.")
        }
        let missed = choice(map, "missed", "", ["run", "skip"]).flatMap(MissedPolicy.init) ?? .run
        let place = choice(map, "where", "", ["mac", "anywhere"])
        options.location = place == "anywhere" ? .anyDevice : .needsMac
        if let model = string(map, "model", "") {
            if ModelArgument(model) == nil { report("model", "`model` takes apple, pcc, or a provider and model such as anthropic:claude-sonnet-4-5.") } else { options.model = model }
        }
        if let retries = int(map, "retries", "", 0...RoutineOptions.maxRetries) { options.retries = retries }
        if let delay = seconds(map, "retry_delay", "", RoutineOptions.minBackoff...RoutineOptions.maxBackoff) { options.retryBackoff = delay }
        options.goalID = string(map, "goal", "")
        let allow = allowList(map)
        let parsedSteps = steps(map, park: options.parkMinutes * 60, hasTrigger: check != nil)
        if place == "anywhere", !parsedSteps.isEmpty { report("where", "A routine with steps runs on the Mac: the phone has no shell or step runner. Remove `where: anywhere`.") }
        if body.isEmpty, parsedSteps.isEmpty { report("", "A routine needs a prompt after the settings, or steps.") }
        if !body.fits(characters: RickLimits.Goal.maxCharacters) { report("", "The prompt takes at most \(RickLimits.Goal.maxCharacters.formatted()) characters.") }
        let resolved = schedule ?? (check == nil ? nil : RoutineSchedule.every(seconds: RoutineFile.triggerPoll))
        guard issues.isEmpty, let resolved else { return nil }
        return RoutineFile(kind: .routine, fileName: fileName, id: id, name: name, schedule: resolved, zone: zone, missed: missed, check: check, options: options, allow: allow, steps: parsedSteps, body: body, heartbeat: nil)
    }

    mutating func allowList(_ map: [String: JSONValue]) -> [String] {
        guard let items = list(map, "allow", "") else { return [] }
        if items.count > RoutineFile.maxAllow { report("allow", "`allow` takes at most \(RoutineFile.maxAllow) entries.") }
        var out: [String] = []
        for (index, item) in items.enumerated() {
            guard let text = item.string, text.wholeMatch(of: /[a-z][a-z0-9_]*\.[a-z][a-z0-9_]*/) != nil else { report("allow[\(index)]", "An allowance is a tool and an action, such as files.write."); continue }
            if out.contains(text) { report("allow[\(index)]", "`\(text)` is listed twice.") } else { out.append(text) }
        }
        return out
    }

    mutating func trigger(_ map: [String: JSONValue]) -> RoutineCheck? {
        guard let fields = object(map, "trigger", "") else { return nil }
        let kinds: [String: [String]] = ["file-changed": ["path"], "calendar-changed": ["hours"], "calendar-lead": ["minutes", "query"], "task-finished": [], "mail-changed": ["query"], "messages-changed": ["query"]]
        guard let on = string(fields, "on", "trigger") else { if fields["on"] == nil { report("trigger", "A trigger needs `on:`, one of \(kinds.keys.sorted().joined(separator: ", ")).") }; return nil }
        guard let extra = kinds[on] else { report("trigger.on", "Unknown trigger `\(on)`. Valid: \(kinds.keys.sorted().joined(separator: ", ")).") ; return nil }
        keys(fields, at: "trigger", allowed: ["on"] + extra)
        switch on {
        case "file-changed":
            guard let path = string(fields, "path", "trigger") else { if fields["path"] == nil { report("trigger", "`file-changed` needs `path:`.") }; return nil }
            guard path.hasPrefix("/") || path.hasPrefix("~"), path.count <= 1024 else { report("trigger.path", "`path` is an absolute path or starts with ~."); return nil }
            #if os(macOS)
            return .fileChanged(path: (path as NSString).expandingTildeInPath)
            #else
            return .fileChanged(path: path)
            #endif
        case "calendar-changed": return .calendarChanged(hours: int(fields, "hours", "trigger", 1...RoutineCheck.maxLookAhead) ?? RoutineCheck.defaultLookAhead)
        case "calendar-lead":
            guard let minutes = int(fields, "minutes", "trigger", 1...RoutineCheck.maxLead) else { if fields["minutes"] == nil { report("trigger", "`calendar-lead` needs `minutes:`.") }; return nil }
            return .calendarLead(minutes: minutes, query: query(fields))
        case "mail-changed": return .mailChanged(query: query(fields))
        case "messages-changed": return .messagesChanged(query: query(fields))
        default: return .taskFinished
        }
    }

    mutating func query(_ fields: [String: JSONValue]) -> String? {
        guard let text = string(fields, "query", "trigger") else { return nil }
        if text.count > RoutineCheck.maxQuery { report("trigger.query", "`query` takes at most \(RoutineCheck.maxQuery) characters."); return nil }
        return text
    }

    // MARK: steps

    static let timeoutCaps = ["tool": 3_600, "run": 300, "llm": 600, "approval": RoutineStep.maxTimeout]
    static let actionKeys = ["tool": ["tool", "args"], "run": ["run", "cwd", "env", "stdin", "parse"], "llm": ["llm", "input", "schema", "max_tokens"], "approval": ["approval", "preview", "on_decline"]]

    mutating func steps(_ map: [String: JSONValue], park: Int, hasTrigger: Bool) -> [RoutineStep] {
        guard let items = list(map, "steps", "") else { return [] }
        guard items.count <= RoutineFile.maxSteps else { report("steps", "A routine takes at most \(RoutineFile.maxSteps) steps."); return [] }
        var out: [RoutineStep] = []
        for (index, item) in items.enumerated() {
            guard let fields = item.object else { report("steps[\(index)]", "A step is `id: name` then one of tool, run, llm or approval."); continue }
            if let step = step(fields, "steps[\(index)]", park: park, earlier: out) { out.append(step) }
        }
        guard issues.isEmpty else { return out }
        for (index, step) in out.enumerated() {
            let base = "steps[\(index)]"
            for ref in step.refs + (step.when.map { [$0.ref] } ?? []) {
                guard let parsed = StepRef(ref) else { continue }
                switch parsed.head {
                case "trigger": if !hasTrigger { report(base, "`$\(ref)` needs a `trigger` on this routine.") }
                case "run": break
                default:
                    guard let from = out[..<index].firstIndex(where: { $0.id == parsed.head }) else { report(base, "`$\(ref)` names step `\(parsed.head)`, which has not run before this step."); continue }
                    if out[from].when != nil, step.when == nil { report(base, "Step `\(parsed.head)` may be skipped by its `when`. Give this step a `when` too.") }
                    if parsed.property == "json", !Self.producesJSON(out[from]) { report(base, "`$\(ref)` needs `parse: json` on step `\(parsed.head)`, or a `schema` on an llm step.") }
                }
            }
        }
        if out.filter(\.reports).count > 1 { report("steps", "At most one step takes `report: true`.") }
        return out
    }

    static func producesJSON(_ step: RoutineStep) -> Bool {
        switch step.action {
        case .run(_, _, _, _, let parse): parse
        case .llm(_, _, let schema, _): schema != nil
        default: false
        }
    }

    mutating func step(_ fields: [String: JSONValue], _ base: String, park: Int, earlier: [RoutineStep]) -> RoutineStep? {
        let kinds = ["tool", "run", "llm", "approval"].filter { fields[$0] != nil }
        guard kinds.count == 1, let kind = kinds.first else {
            report(base, kinds.isEmpty ? "A step needs one of tool, run, llm or approval." : "A step takes only one of tool, run, llm or approval, not \(kinds.joined(separator: " and ")).")
            return nil
        }
        if kind == "llm", fields["model"] != nil { report(Self.join(base, "model"), "A model is chosen for the whole routine with `model`, not inside an llm step.") }
        else { keys(fields, at: base, allowed: ["id", "when", "timeout", "on_error", "max_output", "report"] + Self.actionKeys[kind]!) }
        let before = issues.count
        var id = string(fields, "id", base)
        if let found = id {
            if found.wholeMatch(of: /[a-z][a-z0-9_]{0,31}/) == nil { report(Self.join(base, "id"), "A step id starts with a lowercase letter, then lowercase letters, digits or _, at most 32 characters."); id = nil }
            else if StepRef.reserved.contains(found) { report(Self.join(base, "id"), "`\(found)` is reserved. Choose another step id."); id = nil }
            else if earlier.contains(where: { $0.id == found }) { report(Self.join(base, "id"), "Step id `\(found)` is used twice."); id = nil }
        } else if fields["id"] == nil { report(base, "A step needs an `id`.") }
        let action: RoutineStep.Action?
        switch kind {
        case "tool": action = tool(fields, base)
        case "run": action = run(fields, base)
        case "llm": action = llm(fields, base)
        default: action = approval(fields, base)
        }
        var condition: StepCondition?
        if let text = string(fields, "when", base) {
            do { condition = try StepCondition(parsing: text) } catch { report(Self.join(base, "when"), (error as? RoutineError)?.message ?? error.localizedDescription) }
        }
        let timeout = seconds(fields, "timeout", base, 1...Self.timeoutCaps[kind]!) ?? RoutineStep.defaultTimeout(of: kind, park: park)
        let continues = choice(fields, "on_error", base, ["stop", "continue"]) == "continue"
        let maxOutput = int(fields, "max_output", base, 1...RoutineStep.maxMaxOutput) ?? RoutineStep.defaultMaxOutput
        let reports = bool(fields, "report", base) ?? false
        guard issues.count == before, let id, let action else { return nil }
        return RoutineStep(id: id, action: action, when: condition, timeout: timeout, continuesOnError: continues, maxOutput: maxOutput, reports: reports)
    }

    mutating func tool(_ fields: [String: JSONValue], _ base: String) -> RoutineStep.Action? {
        guard let name = string(fields, "tool", base) else { return nil }
        if RoutineFile.forbiddenTools.contains(name) {
            report(Self.join(base, "tool"), name == "shell" ? "A step runs shell with `run:`, not `tool: shell`." : "`\(name)` cannot be called from a step.")
            return nil
        }
        return .tool(name: name, args: object(fields, "args", base).map(JSONValue.object) ?? .object([:]))
    }

    mutating func run(_ fields: [String: JSONValue], _ base: String) -> RoutineStep.Action? {
        guard let raw = string(fields, "run", base, oneLine: false) else { return nil }
        let command = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // The limits ShellTool puts on one command.
        if command.isEmpty || command.count > 6_000 || command.split(separator: "\n", omittingEmptySubsequences: false).count > 80 { report(Self.join(base, "run"), "`run` takes a command of 1 to 6,000 characters and at most 80 lines.") }
        var cwd = string(fields, "cwd", base)
        if let found = cwd, !(found.hasPrefix("/") || found.hasPrefix("~")) { report(Self.join(base, "cwd"), "`cwd` is an absolute folder or starts with ~."); cwd = nil }
        var env: [String: StepTemplate] = [:]
        if let given = object(fields, "env", base) {
            if given.count > RoutineFile.maxEnv { report(Self.join(base, "env"), "`env` takes at most \(RoutineFile.maxEnv) variables.") }
            for key in given.keys.sorted() {
                guard key.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil else { report(Self.join(Self.join(base, "env"), key), "`\(key)` is not a variable name."); continue }
                if let text = string(given, key, Self.join(base, "env"), oneLine: false) { env[key] = StepTemplate(text) }
            }
        }
        let stdin = string(fields, "stdin", base, oneLine: false).map(StepTemplate.init)
        var parseJSON = false
        if let word = choice(fields, "parse", base, ["json"]) { parseJSON = word == "json" }
        return .run(command: command, cwd: cwd, env: env, stdin: stdin, parseJSON: parseJSON)
    }

    mutating func llm(_ fields: [String: JSONValue], _ base: String) -> RoutineStep.Action? {
        guard let prompt = string(fields, "llm", base, oneLine: false) else { return nil }
        let input = value(fields, "input", base)
        let schema = value(fields, "schema", base)
        if let schema { self.schema(schema, Self.join(base, "schema"), depth: 0) }
        let tokens = int(fields, "max_tokens", base, 1...RoutineStep.maxLLMTokens) ?? RoutineStep.defaultLLMTokens
        return .llm(prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines), input: input, schema: schema, maxTokens: tokens)
    }

    mutating func approval(_ fields: [String: JSONValue], _ base: String) -> RoutineStep.Action? {
        guard let message = string(fields, "approval", base, oneLine: false) else { return nil }
        let preview = string(fields, "preview", base).map(StepTemplate.init)
        return .approval(message: StepTemplate(message.trimmingCharacters(in: .whitespacesAndNewlines)), preview: preview, declineStops: choice(fields, "on_decline", base, ["stop", "continue"]) != "continue")
    }

    /// The JSON Schema subset an llm step's `schema` may use.
    mutating func schema(_ value: JSONValue, _ path: String, depth: Int) {
        guard let fields = value.object else { report(path, "A schema is `type:` and the keys that go with it."); return }
        guard depth < 8 else { report(path, "A schema nests at most 8 levels."); return }
        keys(fields, at: path, allowed: ["type", "properties", "required", "enum", "items", "minimum", "maximum", "maxLength"])
        if let type = fields["type"], !(type.string.map { ["object", "array", "string", "number", "integer", "boolean", "null"].contains($0) } ?? false) { report(Self.join(path, "type"), "`type` takes object, array, string, number, integer, boolean or null.") }
        if let properties = fields["properties"] {
            if let named = properties.object { for key in named.keys.sorted() { schema(named[key]!, Self.join(Self.join(path, "properties"), key), depth: depth + 1) } } else { report(Self.join(path, "properties"), "`properties` takes `name: schema` lines.") }
        }
        if let required = fields["required"], !(required.array?.allSatisfy { $0.string != nil } ?? false) { report(Self.join(path, "required"), "`required` takes a list of property names.") }
        if let items = fields["items"] { schema(items, Self.join(path, "items"), depth: depth + 1) }
        if let options = fields["enum"], options.array?.isEmpty ?? true { report(Self.join(path, "enum"), "`enum` takes a list of the allowed values.") }
        for key in ["minimum", "maximum"] where fields[key].map({ if case .number = $0 { false } else { true } }) ?? false { report(Self.join(path, key), "`\(key)` takes a number.") }
        if let length = fields["maxLength"], (length.int ?? -1) < 0 { report(Self.join(path, "maxLength"), "`maxLength` takes a whole number.") }
    }

    // MARK: heartbeat

    mutating func heartbeat(_ map: [String: JSONValue], body: String, fileName: String) -> RoutineFile? {
        keys(map, at: "", allowed: RoutineFile.heartbeatKeys)
        let (zone, shared) = common(map, notify: .worthIt, minutes: HeartbeatSpec.defaultMinutes, tokens: HeartbeatSpec.defaultTokens, park: HeartbeatSpec.defaultPark)
        var options = shared
        let every = seconds(map, "every", "", HeartbeatSpec.minimumEvery...HeartbeatSpec.maximumEvery) ?? HeartbeatSpec.defaultEvery
        options.wake = bool(map, "wake", "") ?? true
        var spec = HeartbeatSpec(every: every)
        if let window = string(map, "active", "") {
            let match = window.wholeMatch(of: /(\d{1,2}):(\d{2})-(\d{1,2}):(\d{2})/)
            let parts = match.map { [$0.1, $0.2, $0.3, $0.4].map { Int($0)! } }
            if let parts, parts[0] < 24, parts[2] < 24, parts[1] < 60, parts[3] < 60, (parts[0], parts[1]) != (parts[2], parts[3]) {
                spec.activeFrom = parts[0] * 60 + parts[1]
                spec.activeTo = parts[2] * 60 + parts[3]
            } else {
                report("active", "`active` is a window of two different times such as \"08:00-22:00\". It may wrap midnight.")
            }
        }
        if let items = list(map, "tasks", "") {
            if items.count > RoutineFile.maxTasks { report("tasks", "At most \(RoutineFile.maxTasks) tasks.") }
            for (index, item) in items.enumerated() {
                let base = "tasks[\(index)]"
                guard let fields = item.object else { report(base, "A task is `name:`, `every:` and `prompt:`."); continue }
                keys(fields, at: base, allowed: ["name", "every", "prompt"])
                let name = string(fields, "name", base, maxCharacters: RoutineFile.maxName), prompt = string(fields, "prompt", base, oneLine: false)
                let interval = seconds(fields, "every", base, every...HeartbeatSpec.maximumEvery) ?? every
                if name == nil, fields["name"] == nil { report(base, "A task needs a `name`.") }
                if prompt == nil, fields["prompt"] == nil { report(base, "A task needs a `prompt`.") }
                if let name, spec.tasks.contains(where: { $0.name == name }) { report(Self.join(base, "name"), "Task name `\(name)` is used twice.") }
                if let name, let prompt { spec.tasks.append(HeartbeatSpec.Task(name: name, every: interval, prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines))) }
            }
        }
        if !body.fits(characters: RickLimits.Goal.maxCharacters) { report("", "The instructions take at most \(RickLimits.Goal.maxCharacters.formatted()) characters.") }
        guard issues.isEmpty else { return nil }
        return RoutineFile(kind: .heartbeat, fileName: "HEARTBEAT.md", id: nil, name: "Heartbeat", schedule: .every(seconds: every), zone: zone, missed: .skip, check: nil, options: options, allow: [], steps: [], body: body, heartbeat: spec)
    }
}
