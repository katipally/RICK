import Foundation
import FoundationModels
import RChat
import RHome
import RComputer
import RTools

@Generable public enum AppToolAction: String, Sendable { case list, help, run, discover, connect }

@Generable public struct AppToolOption: Sendable {
    @Guide(description: "An option name from help, such as title") public var name: String
    @Guide(description: "Its value as text. Numbers and true/false are written as text too") public var value: String
}

@Generable public struct AppToolArguments: Sendable {
    public var action: AppToolAction
    @Guide(description: "help, run, connect: the app's name or bundle id") public var app: String?
    @Guide(description: "help, run: a command name from list or help") public var command: String?
    @Guide(description: "run: the command's option values, one entry per option. Omit when the command takes none") public var args: [AppToolOption]?
    @Guide(description: "discover: the app names or topic words the goal needs, such as presentation keynote slides") public var query: String?
}

/// What the app layer provides that the package cannot: turning an installed app into a CLI, which needs the user's chosen model.
public struct AppToolHooks: Sendable {
    public var connect: (@Sendable (URL) async throws -> AppMap)?
    public init(connect: (@Sendable (URL) async throws -> AppMap)? = nil) { self.connect = connect }
}

/// Typed commands for installed apps. A map is an optional shortcut, never a gate: when a command is unavailable, the driver tools work on any app.
public struct AppTool: Tool, ReadOnlyCall {
    public let name = "app"
    public let description: String
    private static let summary = "App CLIs: list installed ones, help for one app or command, run a command (a quiet, fast shortcut when a map has it; never required, the driver tools work on any app), discover apps on this Mac that could help but are not connected, connect one the user wants. Call help with the app, or list, before run unless you know the exact command names; never guess them. Launching, quitting and opening links is apps. effect automation_not_granted: use the driver tools on that app."
    let gate: ToolGate
    let store: AppMapStore
    var execute: @Sendable (AppCommand, [String: String], AppMap) async throws -> AppCommandResult
    let installed: InstalledAppsCache
    var channels: @Sendable ([URL]) -> [AppChannels] = { urls in let probe = AppProbe.cached(); return urls.map(probe.channels(of:)) }
    let hooks: AppToolHooks
    let readOnly: Bool
    /// The run-time check of the runner, so a command it would refuse never reaches a card.
    var vet: @Sendable (AppCommand, AppMap) async throws -> Void = { _, _ in }
    /// The app-control gate: asks once to let Rick operate apps, and every time for a script app or a destructive command.
    let authorize: @Sendable (_ bundleID: String, _ appName: String, _ risk: AppControlRisk, _ summary: String, _ preview: String?, _ payment: Bool, _ quits: Bool) async throws -> Void
    static let outputLimit = 6_000, discoverLimit = 8, probeLimit = 40

    /// `mapNames` are the installed apps that have a map, listed in the description so the model reaches for `app` before `automation`. Sorted here, so the text is the same every turn the maps are.
    public init(gate: ToolGate, store: AppMapStore, mapNames: [String] = [], runner: AppCommandRunner = AppCommandRunner(), installed: InstalledAppsCache = InstalledAppsCache(), hooks: AppToolHooks = AppToolHooks(), readOnly: Bool = false,
                authorize: @escaping @Sendable (String, String, AppControlRisk, String, String?, Bool, Bool) async throws -> Void) {
        description = Self.describing(mapNames)
        self.gate = gate; self.store = store; self.installed = installed; self.hooks = hooks; self.readOnly = readOnly; self.authorize = authorize
        execute = { try await runner.run($0, args: $1, in: $2) }
        vet = { _ = try await runner.vet($0, in: $1) }
    }

    init(gate: ToolGate, store: AppMapStore, mapNames: [String] = [], execute: @escaping @Sendable (AppCommand, [String: String], AppMap) async throws -> AppCommandResult,
         installed: InstalledAppsCache, channels: @escaping @Sendable ([URL]) -> [AppChannels], hooks: AppToolHooks, readOnly: Bool = false,
         vet: @escaping @Sendable (AppCommand, AppMap) async throws -> Void = { _, _ in },
         authorize: @escaping @Sendable (String, String, AppControlRisk, String, String?, Bool, Bool) async throws -> Void) {
        description = Self.describing(mapNames)
        self.gate = gate; self.store = store; self.execute = execute; self.installed = installed; self.channels = channels; self.hooks = hooks; self.readOnly = readOnly; self.vet = vet; self.authorize = authorize
    }

    static func describing(_ names: [String]) -> String {
        let sorted = Set(names).sorted { ($0.lowercased(), $0) < ($1.lowercased(), $1) }
        return sorted.isEmpty ? summary : summary + " Maps: " + sorted.joined(separator: ", ") + "."
    }

    /// run is left out: whether a command only reads comes from the app's map, which a synchronous check cannot reach.
    public func isReadOnly(_ a: AppToolArguments) -> Bool { [.list, .help, .discover].contains(a.action) }

    public func call(arguments a: AppToolArguments) async throws -> String {
        switch a.action {
        case .list: return try await gate.run(name, "list", ask: { nil }) { await list() }
        case .help: return try await gate.run(name, "help", a.app ?? "", ask: { nil }) { await help(a.app.nonEmpty, a.command.nonEmpty) }
        case .run: return try await run(a)
        case .discover: return try await gate.run(name, "discover", a.query ?? "", ask: { nil }) { await discover(a.query ?? "") }
        case .connect: return try await connect(a.app.nonEmpty)
        }
    }

    enum Effect: String { case done, refused, failed }

    static func reply(_ effect: Effect, _ body: String = "", hint: String? = nil) -> String {
        (["effect: \(effect.rawValue)"] + (hint.map { ["hint: \($0)"] } ?? []) + (body.isEmpty ? [] : [body])).joined(separator: "\n")
    }

    private func list() async -> String {
        let maps = await store.list()
        guard !maps.isEmpty else { return "No app CLIs are connected. Use discover to find apps that could be." }
        let rows = maps.map { map in
            "\(map.appName) (\(map.bundleID)): \(map.summary.oneLine.clipped(120)). Commands: " + map.groups.flatMap(\.commands).filter(\.enabled).map(\.name).joined(separator: ", ")
        }
        return rows.joined(separator: "\n").clipped(Self.outputLimit)
    }

    private func help(_ app: String?, _ command: String?) async -> String {
        guard let app else { return await list() }
        let hit = await lookup(app)
        guard let map = hit.map else { return hit.failure }
        return AppMapText.help(for: map, command: command).clipped(Self.outputLimit)
    }

    /// The map `app` names, or the reply that says why none did: not connected, or several fit.
    private func lookup(_ app: String) async -> (map: AppMap?, failure: String) {
        do {
            if let map = try await store.find(app) { return (map, "") }
            return (nil, await missing(app))
        } catch { return (nil, Self.reply(.failed, hint: error.localizedDescription)) }
    }

    private func missing(_ app: String) async -> String {
        let names = await store.list().map(\.appName)
        return Self.reply(.failed, hint: "No app CLI matches \(app)." + (names.isEmpty ? "" : " Connected: " + names.joined(separator: ", ") + ".") + " discover finds apps that can be connected, or use the driver tools.")
    }

    private func run(_ a: AppToolArguments) async throws -> String {
        guard let app = a.app.nonEmpty, let name = a.command.nonEmpty else { return Self.reply(.refused, hint: "Provide app and command. help lists them.") }
        let hit = await lookup(app)
        guard let map = hit.map else { return hit.failure }
        guard let command = map.command(named: name) else {
            return Self.reply(.failed, hint: "No command \(name) in \(map.appName). Valid commands: " + map.commands.filter(\.enabled).map(\.name).joined(separator: ", ") + ".\n" + AppMapText.help(for: map).clipped(Self.outputLimit))
        }
        guard command.enabled else { return Self.reply(.refused, hint: "\(command.name) is turned off by the user.") }
        let values: [String: String]
        do { values = try Self.arguments(a.args); _ = try AppCommandRunner.coerce(command, values) }
        catch { return Self.reply(.refused, hint: error.localizedDescription + "\n" + AppMapText.help(for: map, command: name)) }
        do { try await vet(command, map) } catch let error as AppsError {
            if case .automationNotGranted(let app) = error { return AutomationConsent.notGrantedReply(app, bundleID: map.bundleID) }
            if case .refused = error { return Self.reply(.refused, hint: error.localizedDescription) }
            return Self.reply(.failed, hint: error.localizedDescription)
        }
        let shown = values.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.clipped(80))" }.joined(separator: " ")
        let risk = max(command.risk, AppMapValidator.risk(of: command))
        if readOnly, risk != .read { return Self.reply(.refused, hint: "The user asked for no changes this turn, so nothing was changed. Describe the change in chat instead.") }
        let summary = "\(map.appName): \(command.summary.oneLine.clipped(120)) (\(command.name) \(shown))"
        return try await gate.run(self.name, "run", "\(map.appName) \(command.name)", ask: { nil }, reads: risk == .read) {
            do { try await authorize(map.bundleID, map.appName, AppControlRisk(risk), summary, risk == .read ? nil : AppCommandRunner.preview(command, values), risk != .read && ActionText.isPayment([command.name]), risk != .read && ActionText.isQuit([command.name])) }
            catch ChatError.declined(let why) { return Self.reply(.refused, hint: why) }
            func attempt() async throws -> String {
                do {
                    let result = try await execute(command, values, map)
                    let text = result.output + (result.truncated ? "\n[output was cut]" : "")
                    if let status = result.exitStatus, status != 0 { return Self.reply(.failed, text.clipped(Self.outputLimit), hint: "\(command.name) exited with status \(status).") }
                    return Self.reply(.done, text.isEmpty ? "(no output)" : text.clipped(Self.outputLimit), hint: "via \(result.route.rawValue)")
                } catch let error as AppsError {
                    if case .automationNotGranted(let app) = error { return AutomationConsent.notGrantedReply(app, bundleID: map.bundleID) }
                    return Self.reply(.failed, hint: error.localizedDescription)
                }
            }
            guard risk != .read else { return try await attempt() }
            let sends = command.name.split(separator: "-").contains("send")
            return try await gate.audited(self.name, command.name, Ask(summary, risk == .destructive ? (sends ? .externalEffect : .destructive) : .reversibleWrite), attempt)
        }
    }

    /// Every value is text. A repeated or blank name is refused rather than guessed at.
    static func arguments(_ options: [AppToolOption]?) throws -> [String: String] {
        var values: [String: String] = [:]
        for option in options ?? [] {
            let name = option.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw AppsError.invalidArgument("Every args entry needs a name.") }
            guard values.updateValue(option.value, forKey: name) == nil else { throw AppsError.invalidArgument("\(name) is given twice.") }
        }
        return values
    }

    private func discover(_ query: String) async -> String {
        let connected = Set(await store.list().map(\.bundleID))
        let ranked = AppDiscovery.rank(await installed.apps().filter { !connected.contains($0.id) }, query: query)
        var found: [(MacApp, AppChannels)] = []
        let candidates = Array(ranked.prefix(Self.probeLimit))
        for (app, channel) in zip(candidates, channels(candidates.map(\.url))) where channel.canGenerate && found.count < Self.discoverLimit { found.append((app, channel)) }
        guard !found.isEmpty else { return "No installed app that is not yet connected fits" + (query.isEmpty ? "." : " \"\(query)\". Try other app names, or use the driver tools.") }
        let rows = found.map { app, channel in
            let via = [channel.scriptable ? "AppleScript" : nil, channel.urlSchemes.isEmpty ? nil : "URL scheme", channel.bundledCLIs.isEmpty && channel.pathLinks.isEmpty ? nil : "command line"].compactMap { $0 }.joined(separator: ", ")
            return "\(app.name) (\(app.id))" + (app.category.isEmpty ? "" : " [\(app.category)]") + ": " + via
        }
        return "Apps that can be connected, best match first:\n" + rows.joined(separator: "\n") + "\nSuggest one to the user. Run connect only when they agree; it asks again."
    }

    private func connect(_ query: String?) async throws -> String {
        guard let query else { return Self.reply(.refused, hint: "Provide app: a name or bundle id from discover.") }
        guard let hook = hooks.connect else { return Self.reply(.refused, hint: "Connecting apps is not available here.") }
        if readOnly { return Self.reply(.refused, hint: "The user asked for no changes this turn, so nothing was connected.") }
        do {
            if let map = try await store.find(query) { return Self.reply(.done, "\(map.appName) is already connected.\n" + AppMapText.help(for: map).clipped(Self.outputLimit)) }
        } catch { return Self.reply(.failed, hint: error.localizedDescription) }
        let slug = AppMapStore.slug(query)
        guard let app = await installed.apps().first(where: { $0.id.lowercased() == query.lowercased() || AppMapStore.slug($0.name) == slug }) else { return Self.reply(.failed, hint: "No installed app matches \(query).") }
        guard channels([app.url]).first?.canGenerate == true else { return Self.reply(.refused, hint: "\(app.name) has no scripting, URL scheme or command line to connect. Use the driver tools.") }
        return try await gate.run(name, "connect", app.name, ask: { Ask("Connect \(app.name) so Rick can use it?", .system) }, scope: { app.id }) {
            do {
                let map = try await hook(app.url)
                return Self.reply(.done, "Connected \(map.appName).\n" + AppMapText.help(for: map).clipped(Self.outputLimit))
            } catch let error as AppsError {
                return Self.reply(.failed, hint: error.localizedDescription)
            }
        }
    }
}

private typealias Ask = ToolGate.Ask

private extension Optional where Wrapped == String {
    var nonEmpty: String? { self.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0.trimmingCharacters(in: .whitespacesAndNewlines) } }
}

enum AppDiscovery {
    private static let stopWords: Set<String> = ["the", "and", "for", "with", "that", "this", "from", "into", "app", "apps", "use", "using", "open", "can", "help", "make", "create"]

    /// Apps whose name or category shares a word with `query`, best first (a name hit 10, a category hit 3). An empty query keeps every app in name order. O(apps x words).
    static func rank(_ apps: [MacApp], query: String) -> [MacApp] {
        let words = query.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count > 2 && !stopWords.contains($0) }.map { $0.count > 3 && $0.hasSuffix("s") ? String($0.dropLast()) : $0 }
        guard !words.isEmpty else { return apps }
        let scored = apps.compactMap { app -> (MacApp, Int)? in
            let name = app.name.lowercased(), category = app.category.lowercased()
            let score = words.reduce(0) { $0 + (name.contains($1) ? 10 : 0) + (!category.isEmpty && category.contains($1) ? 3 : 0) }
            return score > 0 ? (app, score) : nil
        }
        return scored.enumerated().sorted { ($1.element.1, $0.offset) < ($0.element.1, $1.offset) }.map(\.element.0)
    }
}

extension AppControlRisk {
    init(_ risk: AppRisk) { self = switch risk { case .read: .read; case .write: .write; case .destructive: .destructive } }
}

extension AppMap {
    /// What `find` shows for this app: the name, what it is for, and its commands as keywords.
    public var capability: Capability {
        Capability(kind: .cli, name: "rick app " + AppMapStore.slug(appName), summary: "App CLI for \(appName): \(summary.oneLine.clipped(120)). Run with the app tool (action run, app, command); help lists commands.",
                   keywords: [appName, bundleID] + useWhen + commands.filter(\.enabled).map(\.name))
    }
}

extension AppMapText {
    /// The system prompt's App CLI part: the installed apps when there are any, then how to use them. Depends only on the maps and the window, so the cached prefix holds.
    public static func promptSection(of maps: [AppMap], contextTokens: Int) -> String {
        let index = index(of: maps, budget: RickLimits.Context.appToolOutput(window: contextTokens))
        return (index.isEmpty ? "" : index + "\n") + "Prefer an installed App CLI (app tool) over the driver tools for that app. If an app on this Mac could clearly help the user's goal and is not connected, suggest connecting it (app discover) and connect only after the user agrees."
    }
}
