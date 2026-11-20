import AppKit
import Foundation
import RComputer
import RTools

public struct AppCommandResult: Sendable, Equatable {
    public var output: String
    public var truncated: Bool
    public var route: AppRoute
    /// The process exit status for appleScript and cli; nil for url schemes.
    public var exitStatus: Int32?
}

/// Runs one command of a map through its channel. No approval logic: the tool layer decides whether to ask first.
/// Every run re-checks the command with `AppMapValidator.problems`, so an edited map file cannot widen what runs.
public struct AppCommandRunner: Sendable {
    public static let defaultTimeout = Duration.seconds(30), maxTimeout = Duration.seconds(120)
    public static let maxOutputBytes = 64 * 1024, maxValueLength = 10_000

    let process: any ProcessRunning
    var locate: @Sendable (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    var open: @Sendable (URL, URL) async throws -> Void = { try await BackgroundOpen.open($0, with: $1) }

    var granted: @Sendable (String) -> Bool = AutomationConsent.isGranted

    /// The live scripting dictionary of the app at the URL, never anything stored in the map. Nil when it cannot be read, which refuses every script.
    var terms: @Sendable (URL) async -> ScriptTerms?

    public init(process: any ProcessRunning = LiveProcessRunner()) {
        self.process = process
        terms = { await SdefTermsCache.shared.terms(of: $0, process: process) }
    }

    /// `timeout` is clamped to 1 s ... 120 s; nil means 30 s. An appleScript command for an app Rick may not control is refused before anything is sent: `AppsError.automationNotGranted`. Throws `AppsError`.
    public func run(_ command: AppCommand, args: [String: String], in map: AppMap, timeout: Duration? = nil) async throws -> AppCommandResult {
        let appURL = try await vet(command, in: map)
        let values = try Self.coerce(command, args)
        let limit = min(max(timeout ?? Self.defaultTimeout, .seconds(1)), Self.maxTimeout)
        switch command.backend {
        case .appleScript(let source):
            let result = try await process.run(ProcessSpec("/usr/bin/osascript", ["-e", source, "--"] + values.map { $0 ?? "" }, timeout: limit, maxBytes: Self.maxOutputBytes))
            if result.timedOut { throw AppsError.timedOut(map.appName) }
            guard result.status == 0 else {
                if result.output.contains("-1743") || result.output.contains("-1744") { throw AppsError.automationNotGranted(map.appName) }
                throw AppsError.failed("\(map.appName) failed: " + result.output.oneLine.clipped(300))
            }
            return Self.result(result, route: .appleScript)
        case .urlScheme(let template):
            let target = try Self.link(template, command, values)
            do {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { try await open(target, appURL) }
                    group.addTask { try await Task.sleep(for: limit); throw AppsError.timedOut(map.appName) }
                    defer { group.cancelAll() }
                    _ = try await group.next()
                }
            } catch let error as AppsError { throw error } catch is CancellationError { throw CancellationError() } catch {
                throw AppsError.failed("\(map.appName) did not open the link. \(error.localizedDescription)")
            }
            return AppCommandResult(output: "Opened in \(map.appName) without bringing it forward.", truncated: false, route: .urlScheme, exitStatus: nil)
        case .cli(let executable, let argv):
            guard let resolved = AppProbe.resolveCLI(executable, bundle: appURL) else { throw AppsError.refused(["executable is not inside the app"]) }
            let result = try await process.run(ProcessSpec(resolved.path, try Self.arguments(argv, command, values), timeout: limit, maxBytes: Self.maxOutputBytes))
            if result.timedOut { throw AppsError.timedOut(map.appName) }
            return Self.result(result, route: .cli)
        }
    }

    /// The app's location once the command passes `AppMapValidator.problems` against the app's live scripting terms. Throws `AppsError`.
    public func vet(_ command: AppCommand, in map: AppMap) async throws -> URL {
        guard command.enabled else { throw AppsError.disabled(command.name) }
        guard let appURL = locate(map.bundleID), AppProbe.info(of: appURL)?.bundleID == map.bundleID else { throw AppsError.notInstalled(map.bundleID) }
        var live = ScriptTerms.none
        if case .appleScript = command.backend {
            guard granted(map.bundleID) else { throw AppsError.automationNotGranted(map.appName) }
            guard let found = await terms(appURL) else { throw AppsError.refused(["\(map.appName)'s scripting dictionary could not be read, so its script is not run"]) }
            live = found
        }
        let problems = AppMapValidator.problems(in: command, bundleID: map.bundleID, appURL: appURL, terms: live)
        guard problems.isEmpty else { throw AppsError.refused(problems) }
        return appURL
    }

    /// Validated values in declared arg order; nil for an optional arg left out. Accepts `-` or `_` in arg names.
    /// string: any text under 10,000 characters; integer, number: parsed; boolean: true/false/yes/no/1/0;
    /// enum: a choice, case-insensitive; path: absolute or `~`, expanded; date: ISO 8601 (`2027-03-04` or `2027-03-04T09:30:00Z`).
    public static func coerce(_ command: AppCommand, _ args: [String: String]) throws -> [String?] {
        let key = { (name: String) in name.replacing("-", with: "_") }
        let given = Dictionary(args.map { (key($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
        let known = Set(command.args.map { key($0.name) })
        if let stray = given.keys.sorted().first(where: { !known.contains($0) }) { throw AppsError.invalidArgument("Unknown argument \(stray). Known: " + command.args.map(\.name).joined(separator: ", ") + ".") }
        return try command.args.map { arg in
            guard let raw = given[key(arg.name)] else {
                if arg.required { throw AppsError.invalidArgument("Missing required argument \(arg.name).") }
                return nil
            }
            return try coerce(raw, as: arg)
        }
    }

    private static func coerce(_ raw: String, as arg: AppArg) throws -> String {
        let bad = { (why: String) in AppsError.invalidArgument("\(arg.name): \(why)") }
        guard raw.count <= maxValueLength, !raw.contains("\0") else { throw bad("value is too long or has a NUL") }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch arg.type {
        case .string: return raw
        case .integer: guard let value = Int(text) else { throw bad("not an integer") }; return String(value)
        case .number: guard let value = Double(text), value.isFinite else { throw bad("not a number") }; return text
        case .boolean:
            switch text.lowercased() { case "true", "yes", "1": return "true"; case "false", "no", "0": return "false"; default: throw bad("use true or false") }
        case .enumeration:
            guard let choice = arg.choices.first(where: { $0 == text }) ?? arg.choices.first(where: { $0.caseInsensitiveCompare(text) == .orderedSame }) else {
                throw bad("must be one of " + arg.choices.joined(separator: ", "))
            }
            return choice
        case .path:
            let expanded = (text as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/") else { throw bad("use an absolute path or one starting with ~") }
            return URL(fileURLWithPath: expanded).standardizedFileURL.path
        case .date:
            let formats: [Date.ISO8601FormatStyle] = [.iso8601, .iso8601.year().month().day(), .iso8601.year().month().day().time(includingFractionalSeconds: false).timeZone(separator: .omitted)]
            guard formats.contains(where: { (try? $0.parse(text)) != nil }) || text.wholeMatch(of: /\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2})?/) != nil else { throw bad("use an ISO 8601 date, like 2027-03-04 or 2027-03-04T09:30:00Z") }
            return text
        }
    }

    static func link(_ template: String, _ command: AppCommand, _ values: [String?]) throws -> URL {
        var url = template
        for (arg, value) in zip(command.args, values) { url = url.replacing("{\(arg.name)}", with: encode(value ?? "")) }
        guard let target = URL(string: url) else { throw AppsError.invalidArgument("The values do not make a valid URL.") }
        return target
    }

    /// The argv a cli command runs with: each `{arg}` element replaced by its value, and dropped when an optional arg is left out.
    static func arguments(_ argv: [String], _ command: AppCommand, _ values: [String?]) throws -> [String] {
        let byName = Dictionary(uniqueKeysWithValues: zip(command.args.map(\.name), zip(command.args, values)))
        var final: [String] = []
        for element in argv {
            guard let match = element.wholeMatch(of: /(-{1,2}[A-Za-z][\w\-]*=)?\{([^{}]*)\}/) else { final.append(element); continue }
            guard let (arg, value) = byName[String(match.output.2)], let value else { continue }
            if match.output.1 == nil, value.hasPrefix("-"), ![.integer, .number].contains(arg.type) {
                throw AppsError.invalidArgument("\(arg.name) cannot start with a dash.")
            }
            final.append((match.output.1.map(String.init) ?? "") + value)
        }
        return final
    }

    /// What a run will do, for the approval card: the script, the executable name with its argv, or the final link. Nil when the values do not build one.
    public static func preview(_ command: AppCommand, _ args: [String: String]) -> String? {
        guard let values = try? coerce(command, args) else { return nil }
        switch command.backend {
        case .appleScript(let source): return source
        case .urlScheme(let template): return (try? link(template, command, values))?.absoluteString
        case .cli(let executable, let argv):
            guard let final = try? arguments(argv, command, values) else { return nil }
            return ([URL(fileURLWithPath: executable).lastPathComponent] + final).joined(separator: " ")
        }
    }

    /// Only unreserved characters stay, so a value can never add a query pair, a path segment or a fragment.
    static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? ""
    }

    private static func result(_ r: ProcessResult, route: AppRoute) -> AppCommandResult {
        AppCommandResult(output: r.output.trimmingCharacters(in: .whitespacesAndNewlines), truncated: r.droppedBytes > 0, route: route, exitStatus: r.status)
    }
}
