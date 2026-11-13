import Foundation
import RTools

public struct AppMapValidation: Sendable {
    public var map: AppMap
    /// Human-readable: why commands were dropped, and which risks were raised.
    public var issues: [String]
    public init(map: AppMap, issues: [String] = []) { self.map = map; self.issues = issues }
}

/// Deterministic checks on a model-written map. Invalid commands are dropped, not repaired; the map fails only when none survive.
public struct AppMapValidator: Sendable {
    public static let maxCommands = 60, maxGroups = 12, maxArgs = 12, maxScript = 6_000, maxChoices = 20, maxChoiceLength = 40
    static var kebab: some RegexComponent { /[a-z][a-z0-9]*(-[a-z0-9]+)*/ }
    static var argName: some RegexComponent { /[a-z][a-z0-9]*([_-][a-z0-9]+)*/ }
    /// Too generic to belong to one app, or a way out of the app's own surface.
    static let blockedSchemes: Set<String> = ["http", "https", "file", "ftp", "mailto", "tel", "sms", "javascript", "data", "vbscript"]
    /// Programs that run what they are given, with the version suffixes they ship under (python3.12, node20, bash-5.2).
    static var interpreters: some RegexComponent { /(python|pypy|ruby|perl|node|nodejs|deno|bun|lua|luajit|php|java|jshell|pwsh|powershell|osascript|tclsh|wish|swift|swiftc|sh|bash|zsh|dash|ksh|fish|csh|tcsh|env|xargs|open|launchctl|sudo|ssh|curl|wget|nc|osacompile|automator|shortcuts|expect|awk|gawk|sed|make)[0-9.\-]*/.ignoresCase() }
    /// Flags that hand the next argument to an interpreter as code.
    static let codeFlags: Set<String> = ["-c", "-e", "--eval", "--exec", "--command", "-exec", "--require", "-r"]
    static var destructiveWords: some RegexComponent { /\b(delete|remove|empty|quit|send|erase|overwrite|trash|purge|wipe|format|do\s+script|write\s+text|execute|run|do\s+javascript|evaluate)\b/ }
    static var writeWords: some RegexComponent { /\b(make|delete|move|duplicate|save|close|add|import|export|print|send|empty|erase|remove|quit|eject|create|rename|write|append|paste|insert)\b|\bset\s+(the\s+)?(?:(?!\bto\b)[\w ])+?\s+of\s/ }
    static var forbiddenScript: some RegexComponent { /\b(use\s+framework|current\s+application|open\s+for\s+access|open\s+location|display\s+(dialog|alert|notification)|choose\s+(file|folder|from|application|url|color|remote)|mount\s+volume|the\s+clipboard|system\s+attribute|tell\s+me)\b/ }

    let process: any ProcessRunning
    public init(process: any ProcessRunning = LiveProcessRunner()) { self.process = process }

    /// Validates `map` against the app at `appURL`; `terms` is the app's dictionary, the only words its scripts may use besides AppleScript's own grammar.
    /// Throws `AppsError.noValidCommands` when nothing is left.
    public func validate(_ map: AppMap, appURL: URL, terms: ScriptTerms) async throws -> AppMapValidation {
        var issues: [String] = []
        var seen = Set<String>(), kept: [(group: Int, command: AppCommand)] = []
        let groups = map.groups.prefix(Self.maxGroups)
        if map.groups.count > groups.count { issues.append("Kept the first \(Self.maxGroups) groups.") }
        for (g, group) in groups.enumerated() {
            if group.name.wholeMatch(of: Self.kebab) == nil || group.name.count > 32 { issues.append("group \(group.name.oneLine.clipped(40)): dropped, name must be kebab-case, up to 32 characters"); continue }
            for command in group.commands {
                if kept.count >= Self.maxCommands { issues.append("\(command.name): over the \(Self.maxCommands) command limit."); continue }
                let problems = Self.problems(in: command, bundleID: map.bundleID, appURL: appURL, terms: terms) + (seen.contains(command.name) ? ["name is already used"] : [])
                if problems.isEmpty { seen.insert(command.name); kept.append((g, command)) }
                else { issues.append("\(command.name): dropped, " + problems.joined(separator: "; ")) }
            }
        }
        let failures = try await compileFailures(kept.map(\.command), bundleID: map.bundleID)
        var rebuilt = Array(repeating: [AppCommand](), count: groups.count)
        for (g, command) in kept {
            if let failure = failures[command.name] { issues.append("\(command.name): dropped, \(failure)"); continue }
            var command = command
            command.summary = command.summary.oneLine.clipped(200)
            command.args = command.args.map { arg in
                var arg = arg
                arg.summary = arg.summary.oneLine.clipped(120)
                var seen = Set<String>()
                arg.choices = arg.choices.map { $0.oneLine.clipped(Self.maxChoiceLength) }.filter { !$0.isEmpty && seen.insert($0).inserted }.prefix(Self.maxChoices).map { $0 }
                return arg
            }
            let risk = Self.risk(of: command)
            if risk > command.risk { issues.append("\(command.name): risk raised from \(command.risk.rawValue) to \(risk.rawValue)."); command.risk = risk }
            rebuilt[g].append(command)
        }
        let cleaned = groups.enumerated().compactMap { g, group -> CommandGroup? in
            guard !rebuilt[g].isEmpty else { return nil }
            return CommandGroup(name: group.name, summary: group.summary.oneLine.clipped(160), commands: rebuilt[g])
        }
        guard !cleaned.isEmpty else { throw AppsError.noValidCommands(issues) }
        var result = map
        result.groups = cleaned
        result.appName = map.appName.oneLine.clipped(60)
        result.appVersion = map.appVersion.oneLine.clipped(40)
        result.summary = map.summary.oneLine.clipped(300)
        result.useWhen = map.useWhen.map { $0.oneLine.clipped(100) }.filter { !$0.isEmpty }.prefix(8).map { $0 }
        return AppMapValidation(map: result, issues: issues)
    }

    /// Everything checkable without running or compiling anything. The runner repeats it before every run, so a hand-edited file gets the same scrutiny.
    public static func problems(in command: AppCommand, bundleID: String, appURL: URL, terms: ScriptTerms) -> [String] {
        var problems: [String] = []
        if command.name.wholeMatch(of: kebab) == nil || command.name.count > 48 { problems.append("name must be kebab-case, up to 48 characters") }
        if command.args.count > maxArgs { problems.append("more than \(maxArgs) args") }
        var names = Set<String>()
        for arg in command.args {
            if arg.name.wholeMatch(of: argName) == nil || arg.name.count > 32 { problems.append("arg \(arg.name) needs a snake or kebab name") }
            if !names.insert(arg.name.replacing("-", with: "_")).inserted { problems.append("arg \(arg.name) is repeated") }
            if arg.type == .enumeration, arg.choices.allSatisfy({ $0.oneLine.isEmpty }) { problems.append("enum arg \(arg.name) has no choices") }
            if arg.type != .enumeration, !arg.choices.isEmpty { problems.append("arg \(arg.name) has choices but is not an enum") }
        }
        switch command.backend {
        case .appleScript(let source): problems += scriptProblems(source, command: command, bundleID: bundleID, terms: terms)
        case .urlScheme(let template): problems += urlProblems(template, command: command, appURL: appURL)
        case .cli(let executable, let argv): problems += cliProblems(executable, argv, command: command, appURL: appURL)
        }
        return problems
    }

    /// The lowest risk this command's content allows, computed from the command itself: never trust the `risk` a map file stores. Never lowers a risk, and a read-only script keeps `read`.
    /// A bundled program can do anything its flags allow, so a CLI is at least `write`.
    public static func risk(of command: AppCommand) -> AppRisk {
        let text: String
        var floor = AppRisk.read
        switch command.backend {
        case .appleScript(let source):
            guard let code = ScriptFilter.code(source) else { return .destructive }
            text = code.replacing(/\bis\s+(not\s+)?empty\b/, with: " ").replacing(/\b(on|end)\s+run\b/, with: " ")
            if text.contains(writeWords) { floor = .write }
        case .urlScheme(let template): text = template.lowercased().replacing(/\{[^}]*\}/, with: " ")
        case .cli(_, let argv):
            floor = .write
            text = argv.filter { !$0.hasSuffix("}") || $0.hasPrefix("-") }.joined(separator: " ").lowercased()
        }
        let inBody = text.contains(destructiveWords)
        let inName = command.name.replacing("-", with: " ").contains(destructiveWords)
        let nameOnlyAndReadOnly = !inBody && command.risk == .read && floor == .read && command.backend.route == .appleScript
        if inBody || (inName && !nameOnlyAndReadOnly) { return .destructive }
        return max(command.risk, floor)
    }

    // MARK: AppleScript

    private static func scriptProblems(_ source: String, command: AppCommand, bundleID: String, terms: ScriptTerms) -> [String] {
        var problems: [String] = []
        if source.count > maxScript { return ["script is longer than \(maxScript) characters"] }
        if let reason = ScriptFilter.violation(source, app: bundleID) { problems.append(reason) }
        guard let tokens = AppleScriptLexer.tokens(source), let code = ScriptFilter.code(source) else { return problems }
        problems += terms.problems(tokens, bundleID: bundleID)
        if code.contains(forbiddenScript) { problems.append("script uses a forbidden construct (frameworks, dialogs, clipboard, file access or choosers)") }
        for arg in command.args where source.contains("{\(arg.name)}") { problems.append("script uses a {\(arg.name)} placeholder; read argv instead") }
        guard let handler = code.firstMatch(of: /\bon\s+run\s+([a-z_][a-z0-9_]*)/)?.output.1 else { problems.append("script needs an `on run argv` handler"); return problems }
        if !command.args.isEmpty, code.components(separatedBy: String(handler)).count < 3 { problems.append("script never reads its argv") }
        let reads = (try? Regex("\\bitem\\s+(\\d+)\\s+of\\s+\(handler)\\b")).map { code.matches(of: $0).compactMap { Int($0.output[1].substring ?? "") } } ?? []
        if let highest = reads.max(), highest > command.args.count { problems.append("script reads item \(highest) of argv but the command declares \(command.args.count) args") }
        return problems
    }

    private func compileFailures(_ commands: [AppCommand], bundleID: String) async throws -> [String: String] {
        let scripts = commands.compactMap { command -> (String, String)? in
            if case .appleScript(let source) = command.backend { return (command.name, source) }
            return nil
        }
        guard !scripts.isEmpty else { return [:] }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rick-compile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var failures: [String: String] = [:]
        for batch in stride(from: 0, to: scripts.count, by: 4).map({ scripts[$0..<min($0 + 4, scripts.count)] }) {
            try await withThrowingTaskGroup(of: (String, String?).self) { group in
                for (index, (name, source)) in batch.enumerated() {
                    let input = folder.appendingPathComponent("\(name)-\(index).applescript"), output = folder.appendingPathComponent("\(name)-\(index).scpt")
                    try source.write(to: input, atomically: true, encoding: .utf8)
                    group.addTask {
                        let result = try await process.run(ProcessSpec("/usr/bin/osacompile", ["-o", output.path, input.path], timeout: .seconds(20)))
                        if result.timedOut { return (name, "script compile timed out") }
                        return (name, result.status == 0 ? nil : "script does not compile: " + result.output.oneLine.clipped(200))
                    }
                }
                for try await (name, failure) in group { if let failure { failures[name] = failure } }
            }
        }
        return failures
    }

    // MARK: URL scheme

    private static func urlProblems(_ template: String, command: AppCommand, appURL: URL) -> [String] {
        var problems: [String] = []
        guard let scheme = template.firstMatch(of: /^([A-Za-z][A-Za-z0-9+.\-]*):/)?.output.1.lowercased() else { return ["url template must start with a scheme"] }
        if blockedSchemes.contains(scheme) { problems.append("\(scheme): is too generic for one app") }
        else if !AppProbe.urlSchemes(of: appURL).contains(scheme) { problems.append("\(scheme): is not a scheme this app declares") }
        let declared = Set(command.args.map(\.name))
        for name in template.matches(of: /\{([^{}]*)\}/).map({ String($0.output.1) }) where !declared.contains(name) { problems.append("placeholder {\(name)} is not a declared arg") }
        if template.replacing(/\{[^{}]*\}/, with: "x").contains(/[{}\s]/) { problems.append("url template has stray braces or spaces") }
        return problems
    }

    // MARK: CLI

    private static func startsWithShebang(_ file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 2)) == Data("#!".utf8)
    }

    private static func cliProblems(_ executable: String, _ argv: [String], command: AppCommand, appURL: URL) -> [String] {
        var problems: [String] = []
        if let resolved = AppProbe.resolveCLI(executable, bundle: appURL) {
            let names = [resolved.lastPathComponent, executable.split(separator: "/").last.map(String.init) ?? ""]
            if names.contains(where: { $0.wholeMatch(of: interpreters) != nil }) { problems.append("\(resolved.lastPathComponent) is an interpreter, not an app CLI") }
            if startsWithShebang(resolved) { problems.append("\(resolved.lastPathComponent) is a script, not an app CLI") }
            if let main = AppProbe.plist(appURL)?["CFBundleExecutable"] as? String, resolved.path == appURL.appendingPathComponent("Contents/MacOS/" + main).resolvingSymlinksInPath().path {
                problems.append("\(resolved.lastPathComponent) is the app itself, not a command line tool")
            }
        } else { problems.append("executable \(executable) does not resolve to a file inside the app") }
        for element in argv where codeFlags.contains(element.split(separator: "=", maxSplits: 1).first.map { $0.lowercased() } ?? "") { problems.append("argv element \(element) hands code to an interpreter") }
        let declared = Set(command.args.map(\.name))
        for element in argv where element.contains(/[{}]/) {
            guard let name = element.wholeMatch(of: /(?:-{1,2}[A-Za-z][\w\-]*=)?\{([^{}]*)\}/)?.output.1 else { problems.append("argv element \(element) must be a literal, {arg} or --flag={arg}"); continue }
            if !declared.contains(String(name)) { problems.append("placeholder {\(name)} is not a declared arg") }
        }
        return problems
    }
}
