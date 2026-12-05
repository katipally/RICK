import Foundation
import RTools

/// What a generated app CLI is: a typed command map. Nothing in it is ever executed as code; each command names one vetted channel.
public struct AppMap: Codable, Sendable, Equatable {
    public static let currentSchema = 1
    public var schemaVersion: Int
    public var bundleID: String
    public var appName: String
    /// The app's version the map was made for.
    public var appVersion: String
    public var generatedAt: Date
    /// Counts the maps made for this app, from 1. A map is never remade on its own: only Regenerate makes the next version.
    public var version: Int
    /// The map stays as it is until Regenerate. Only the copy saved when the person switches a command of a shipped map is unpinned: it follows the shipped map, so commands a newer Rick ships reach it.
    public var pinned: Bool
    /// What the app is for, one or two sentences.
    public var summary: String
    /// Short goals or situations where the app helps. Used for suggestions.
    public var useWhen: [String]
    public var groups: [CommandGroup]

    public init(schemaVersion: Int = AppMap.currentSchema, bundleID: String, appName: String, appVersion: String = "", generatedAt: Date = Date(), version: Int = 1, pinned: Bool = true, summary: String, useWhen: [String] = [], groups: [CommandGroup]) {
        self.schemaVersion = schemaVersion; self.bundleID = bundleID; self.appName = appName; self.appVersion = appVersion
        self.generatedAt = generatedAt; self.version = version; self.pinned = pinned; self.summary = summary; self.useWhen = useWhen; self.groups = groups
    }

    /// `version` and `pinned` came after the first maps were written, so a file without them reads as version 1, pinned, unless it carries the date of the shipped map in the decoder's `shippedDates`: then it is the copy a command switch saved, and it follows that map. A generated map is dated when it is made.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        bundleID = try c.decode(String.self, forKey: .bundleID)
        appName = try c.decode(String.self, forKey: .appName)
        appVersion = try c.decode(String.self, forKey: .appVersion)
        generatedAt = try c.decode(Date.self, forKey: .generatedAt)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? ((decoder.userInfo[Self.shippedDatesKey] as? [String: Date])?[bundleID] != generatedAt)
        summary = try c.decode(String.self, forKey: .summary)
        useWhen = try c.decode([String].self, forKey: .useWhen)
        groups = try c.decode([CommandGroup].self, forKey: .groups)
    }

    public var commands: [AppCommand] { groups.flatMap(\.commands) }

    public func command(named name: String) -> AppCommand? { commands.first { $0.name == name } }

    private static let shippedDatesKey = CodingUserInfoKey(rawValue: "shippedDates")!

    /// `shippedDates`: each shipped map's `generatedAt` by bundle id, given when reading the person's own maps.
    public static func decode(_ data: Data, shippedDates: [String: Date] = [:]) throws -> AppMap {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        decoder.userInfo[Self.shippedDatesKey] = shippedDates
        return try decoder.decode(AppMap.self, from: data)
    }

    public func json(pretty: Bool = true) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

public struct CommandGroup: Codable, Sendable, Equatable {
    public var name: String
    public var summary: String
    public var commands: [AppCommand]

    public init(name: String, summary: String = "", commands: [AppCommand]) {
        self.name = name; self.summary = summary; self.commands = commands
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        commands = try c.decodeIfPresent([AppCommand].self, forKey: .commands) ?? []
    }
}

public enum AppRisk: String, Codable, Sendable, Comparable, CaseIterable {
    case read, write, destructive
    private var rank: Int { switch self { case .read: 0; case .write: 1; case .destructive: 2 } }
    public static func < (a: AppRisk, b: AppRisk) -> Bool { a.rank < b.rank }
}

public struct AppCommand: Codable, Sendable, Equatable {
    /// Kebab-case, unique across the whole map.
    public var name: String
    public var summary: String
    public var risk: AppRisk
    public var args: [AppArg]
    public var backend: AppBackend
    public var enabled: Bool

    public init(name: String, summary: String, risk: AppRisk, args: [AppArg] = [], backend: AppBackend, enabled: Bool = true) {
        self.name = name; self.summary = summary; self.risk = risk; self.args = args; self.backend = backend; self.enabled = enabled
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        risk = try c.decode(AppRisk.self, forKey: .risk)
        args = try c.decodeIfPresent([AppArg].self, forKey: .args) ?? []
        backend = try c.decode(AppBackend.self, forKey: .backend)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }
}

public enum AppArgType: String, Codable, Sendable, CaseIterable {
    case string, integer, number, boolean, path, date
    /// Values come from `AppArg.choices`.
    case enumeration = "enum"
}

public struct AppArg: Codable, Sendable, Equatable {
    /// Snake or kebab case. Also the `{placeholder}` name in url templates and cli argv.
    public var name: String
    public var type: AppArgType
    public var required: Bool
    public var summary: String
    /// The allowed values of an `enumeration`; empty for every other type.
    public var choices: [String]

    public init(name: String, type: AppArgType = .string, required: Bool = false, summary: String = "", choices: [String] = []) {
        self.name = name; self.type = type; self.required = required; self.summary = summary; self.choices = choices
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        type = try c.decodeIfPresent(AppArgType.self, forKey: .type) ?? .string
        required = try c.decodeIfPresent(Bool.self, forKey: .required) ?? false
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        choices = try c.decodeIfPresent([String].self, forKey: .choices) ?? []
    }
}

/// The one channel a command runs through. JSON form: `{"kind": "appleScript", "source": "..."}`,
/// `{"kind": "urlScheme", "template": "..."}` or `{"kind": "cli", "executable": "...", "argv": [...]}`.
public enum AppBackend: Codable, Sendable, Equatable {
    /// `on run argv` script that reads its arguments only from `argv`, in declared arg order. Missing optional args arrive as "".
    case appleScript(source: String)
    /// `scheme:...{arg}...` with each placeholder percent-encoded. The scheme must be one the app declares.
    case urlScheme(template: String)
    /// An executable inside the app bundle. Each argv element is a literal, `{arg}`, or `--flag={arg}`.
    case cli(executable: String, argv: [String])

    private enum CodingKeys: String, CodingKey { case kind, source, template, executable, argv }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "appleScript": self = .appleScript(source: try c.decode(String.self, forKey: .source))
        case "urlScheme": self = .urlScheme(template: try c.decode(String.self, forKey: .template))
        case "cli": self = .cli(executable: try c.decode(String.self, forKey: .executable), argv: try c.decodeIfPresent([String].self, forKey: .argv) ?? [])
        case let kind: throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "Unknown backend kind \(kind)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .appleScript(let source): try c.encode("appleScript", forKey: .kind); try c.encode(source, forKey: .source)
        case .urlScheme(let template): try c.encode("urlScheme", forKey: .kind); try c.encode(template, forKey: .template)
        case .cli(let executable, let argv): try c.encode("cli", forKey: .kind); try c.encode(executable, forKey: .executable); try c.encode(argv, forKey: .argv)
        }
    }

    public var route: AppRoute {
        switch self { case .appleScript: .appleScript; case .urlScheme: .urlScheme; case .cli: .cli }
    }
}

public enum AppRoute: String, Codable, Sendable { case appleScript, urlScheme, cli }

/// What one version of an app's CLI changed against an earlier one, by command name, each list in the newer map's order. Turning a command on or off is not a change.
public struct AppMapDiff: Sendable, Equatable {
    public var added: [String], removed: [String], changed: [String]
    public var isEmpty: Bool { added.isEmpty && removed.isEmpty && changed.isEmpty }

    /// O(n) for n commands in the two maps.
    public init(from old: AppMap, to new: AppMap) {
        let before = Dictionary(old.commands.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let after = Set(new.commands.map(\.name))
        func same(_ a: AppCommand, _ b: AppCommand) -> Bool { (a.summary, a.risk, a.args, a.backend) == (b.summary, b.risk, b.args, b.backend) }
        added = new.commands.filter { before[$0.name] == nil }.map(\.name)
        changed = new.commands.filter { command in before[command.name].map { !same($0, command) } ?? false }.map(\.name)
        removed = old.commands.filter { !after.contains($0.name) }.map(\.name)
    }
}

public enum AppsError: Error, LocalizedError, Equatable {
    case notInstalled(String), disabled(String), invalidArgument(String), refused([String])
    case automationNotGranted(String), timedOut(String), failed(String), noValidCommands([String])
    case badModelReply(String), invalidMap(String), notFound(String), ambiguous(String, [String])

    public var errorDescription: String? {
        switch self {
        case .notInstalled(let id): "No installed app has bundle id \(id)."
        case .disabled(let name): "Command \(name) is turned off."
        case .invalidArgument(let detail): detail
        case .refused(let problems): "Refused: " + problems.joined(separator: "; ")
        case .automationNotGranted(let app): AutomationConsent.notGrantedHint(app)
        case .timedOut(let app): "\(app) did not answer in time."
        case .failed(let detail): detail
        case .noValidCommands(let issues): "No valid commands were left. " + issues.prefix(8).joined(separator: "; ")
        case .badModelReply(let detail): "The model reply could not be used: \(detail)"
        case .invalidMap(let detail): "Invalid app map: \(detail)"
        case .notFound(let query): "No app CLI matches \(query)."
        case .ambiguous(let query, let ids): "\(query) matches several apps: \(ids.joined(separator: ", ")). Use a bundle id, or id:<bundle id>."
        }
    }
}

extension String {
    func clipped(_ limit: Int) -> String { count > limit ? String(prefix(limit - 1)) + "…" : self }
    var oneLine: String { split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces) }
}
