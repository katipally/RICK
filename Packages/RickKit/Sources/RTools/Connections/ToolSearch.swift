import Foundation
import FoundationModels
import os
import RChat
import RHome
import RMCP

/// Which tools every turn sends in full and which wait behind a search (`find`, or the provider's own). The split reads only the names, never the window or the message, so every turn of every conversation lists the same bytes and the prompt cache holds.
public enum ToolDeferral {
    /// The always-loaded set, in the order it is listed. A tool the turn does not have (no model, no task) is simply absent.
    /// The driver's tools are not in it: their schemas are about 11,000 tokens for the core ones, more than the on-device window can carry, so there they are found, not listed. A cloud model lists them in `cloud`.
    public static let core = ["app", "ask_user", "files", "shell", "web", "browse", "memory", "task", UpdatePlanArguments.toolName, "read_skill", "find"]

    /// What a cloud model lists in full: the driver's core tools, `core` and the tools that answer the daily asks in one call, ahead of `task`. Behind a search the model never looked for them and drove Calendar and Reminders by hand.
    /// Their schemas add roughly 1,400 tokens (estimated from the schema text, not measured), under 4% of the 32,000 window every model with tools has; any other model keeps `core`.
    public static let cloud: [String] = {
        var list = DriverToolNames.core.sorted() + core
        list.insert(contentsOf: ["calendar", "reminders", "contacts", "schedule", "brief"], at: list.firstIndex(of: "task")!)
        return list
    }()

    /// Most used first, so the manifest lists the daily deferred tools before the rare ones. A tool not listed goes after these, by name.
    public static let priority = ["system", "calendar", "reminders", "contacts", "mail", "messages", "schedule", "personal", "brief", "notify", "clipboard", "shortcuts", "automation", "apps", "meeting_search", "chat_search",
                                  "settings", "models", "connections", "memory_edit", "meetings", "board", "walkthrough", "card"]

    /// The tools of `list` the turn has, in its order, and the rest in the order given. O(n).
    public static func split(_ tools: [any Tool], core list: [String] = core) -> (direct: [any Tool], deferred: [any Tool]) {
        let rank = Dictionary(list.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let direct = tools.filter { rank[$0.name] != nil }.sorted { rank[$0.name]! < rank[$1.name]! }
        return (direct, tools.filter { rank[$0.name] == nil })
    }

    /// What the deferred names may take in `find`'s description: 5% of the window, at most 4,000 tokens. Measured: no (the Hermes agent's tool search budget).
    static func manifestTokens(window: Int) -> Int { min(window / 20, 4_000) }

    /// The deferred tools for the bridge's description, most used first: a line of name and first sentence each, else the names alone, else as many names as fit and a count.
    /// The text depends only on the tools, so it never changes the cached prefix. O(n log n).
    static func manifest(of deferred: [any Tool], tokens: Int) -> String {
        let rank = Dictionary(priority.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let tools = deferred.sorted { (rank[$0.name] ?? priority.count, $0.name) < (rank[$1.name] ?? priority.count, $1.name) }
        func fits(_ characters: Int) -> Bool { RickLimits.Tokens.tokens(characters: Double(characters)) <= Double(tokens) }
        let lines = tools.map { "- \($0.name): \(firstSentence($0.description))" }.joined(separator: "\n")
        if fits(lines.count) { return lines }
        let names = tools.map(\.name)
        let all = names.joined(separator: ", ")
        if fits(all.count) { return all }
        var used = 0
        let shown = names.prefix { used += $0.count + 2; return fits(used + 16) }
        return shown.joined(separator: ", ") + ", and \(names.count - shown.count) more"
    }

    private static let summaryCharacters = 60

    private static func firstSentence(_ text: String) -> String {
        let line = text.split(separator: "\n").first.map(String.init) ?? ""
        let sentence = line.range(of: ". ").map { String(line[..<$0.lowerBound]) } ?? line.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard sentence.count > summaryCharacters else { return sentence }
        let clipped = sentence.prefix(summaryCharacters)
        return (clipped.lastIndex(of: " ").map { String(clipped[..<$0]) } ?? String(clipped)).trimmingCharacters(in: CharacterSet(charactersIn: ",;: ")) + "..."
    }
}

/// The catalogs built for recent inputs, so a turn whose tools, skills, servers and probes are unchanged searches the index of the last one instead of indexing every word again.
public final class CatalogCache: Sendable {
    /// Everything a `CapabilityCatalog` is built from, except that a tool counts by name: a description some tools word by window (`update_plan`) must not make each window of one turn build its own catalog.
    public struct Inputs: Equatable, Sendable {
        public var tools: [String]
        public var skills: [[String]]
        public var servers: [String: MCPDependencyStatus]
        public var snapshot: ProbeSnapshot?
        public var appCLIs: [Capability]
        public init(tools: [String], skills: [[String]], servers: [String: MCPDependencyStatus], snapshot: ProbeSnapshot?, appCLIs: [Capability]) {
            self.tools = tools; self.skills = skills; self.servers = servers; self.snapshot = snapshot; self.appCLIs = appCLIs
        }
    }

    private struct Kept { var recent: [(inputs: Inputs, catalog: CapabilityCatalog)] = []; var built = 0 }
    private let kept = OSAllocatedUnfairLock(initialState: Kept())
    private let limit: Int

    /// A turn's windows differ in their tools, so a few catalogs are kept.
    public init(keeping limit: Int = 6) { self.limit = limit }

    /// How many catalogs were built, not found.
    public var built: Int { kept.withLock { $0.built } }

    /// The newest kept catalog for `inputs`, else one made now. The equality check costs far less than indexing every word again.
    public func catalog(for inputs: Inputs, make: () -> CapabilityCatalog) -> CapabilityCatalog {
        if let found = kept.withLock({ $0.recent.first { $0.inputs == inputs }?.catalog }) { return found }
        let made = make()
        kept.withLock { $0.recent = Array(([(inputs, made)] + $0.recent).prefix(limit)); $0.built += 1 }
        return made
    }
}

/// The tools a conversation keeps beyond the fixed list, in the order it first saw them. A conversation lists them from its next turn on and never drops or reorders one, so its tool list only ever grows at the end:
/// the provider's cache holds the tools before the new one, and a past call of a loaded tool still replays as a call instead of a note.
/// Providers without a search of their own (everything but Anthropic) hold what `find` loaded; loading one rewrites the system prompt and messages in the cache once, since tools come first in the prefix.
/// On Anthropic it holds the MCP tools of servers that connected, `find` ones included, appended after the fixed list as deferred tools, which sit outside the cached prefix (`ToolBridge.native`): one write per connection, none per search.
/// Bounded to the newest `limit` conversations. O(names) per call.
public final class LoadedToolMemory: Sendable {
    private struct State { var names: [String: [String]] = [:]; var order: [String] = [] }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let limit: Int
    public init(limit: Int = 64) { self.limit = limit }

    public func names(in conversation: String) -> [String] { state.withLock { $0.names[conversation] ?? [] } }

    /// Adds the names the conversation does not hold yet, after the ones it does.
    public func remember(_ names: [String], in conversation: String) {
        state.withLock { state in
            let known = state.names[conversation] ?? []
            if state.names[conversation] == nil { state.order.append(conversation) }
            state.names[conversation] = known + names.filter { !known.contains($0) }
            while state.order.count > limit { state.names[state.order.removeFirst()] = nil }
        }
    }
}

/// `find` for one turn: the split, the search over the catalog, and the loader that adds what it finds.
public enum ToolBridge {
    /// `tools` is split by `ToolDeferral.split` with `core`; `always` (a skill's own MCP tools) is loaded before the first round, so the listed bytes stay the same with or without a skill, and `catalog` indexes every tool, direct and deferred.
    /// `mcp` finds the real tools of the connected servers that match a search, or nothing.
    public static func list(_ tools: [any Tool], core: [String] = ToolDeferral.core, always: [any Tool] = [], window: Int, trace: ToolTrace = ToolTrace(), results: ResultBudget = .fallback, mcp: (@Sendable (String) async -> [any Tool])? = nil, catalog: ([any Tool]) -> CapabilityCatalog) -> (tools: [any Tool], catalog: CapabilityCatalog) {
        let split = ToolDeferral.split(tools, core: core)
        let building = Perf.begin(.turnCatalog)
        let indexed = catalog(split.direct + always + split.deferred)
        Perf.end(building, "tools=\(split.direct.count + always.count + split.deferred.count)")
        let search = ToolSearchTool(catalog: indexed, deferred: RecoveringTools.wrap(split.deferred), manifest: ToolDeferral.manifest(of: split.deferred, tokens: ToolDeferral.manifestTokens(window: window)), mcp: mcp, trace: trace, results: results)
        search.loader.load(always)
        return (split.direct + [search], indexed)
    }
}

extension ToolBridge {
    /// The list for a provider that searches the tools itself (Anthropic's `defer_loading` and tool search tool): every tool listed on every request, and a `find` that only looks up the catalog and connects servers.
    /// `connect` gives the tools of the servers it is asked to connect; `find` appends them after the list, so the list only ever grows at the end.
    /// The core tools come first as they are, `find` last among them, then the other tools by name, then `late` (MCP tools of connected servers, a skill's own) in the order given, so a server that connects adds tools at the end and moves none.
    /// `catalog` indexes every tool, as in `list`. O(n log n).
    public static func native(_ tools: [any Tool], core: [String] = ToolDeferral.core, late: [any Tool] = [], trace: ToolTrace = ToolTrace(), results: ResultBudget = .fallback, connect: @escaping @Sendable ([String]) async -> [any Tool], catalog: ([any Tool]) -> CapabilityCatalog) -> (tools: [any Tool], catalog: CapabilityCatalog) {
        let split = ToolDeferral.split(tools, core: core)
        let indexed = catalog(split.direct + split.deferred + late)
        let listed = split.direct + [ToolSearchTool(catalog: indexed, connect: connect, trace: trace, results: results)] + split.deferred.sorted { $0.name < $1.name }
        var seen = Set(listed.map(\.name))
        return (listed + late.filter { seen.insert($0.name).inserted }, indexed)
    }
}

@Generable public struct ToolSearchArguments: Sendable {
    @Guide(description: "What you want to do or the thing to work with, in a few words, for example: send an email, calendar, installed apps. Empty lists what is available.") public var query: String
    @Guide(description: "Where to continue a long list. Use the next offset a previous result gave. Omit to start.") public var offset: Int?
}

/// Searches the capability catalog: tools not sent this turn, skills, MCP servers, installed apps and command line tools, each with whether it works now.
/// The tools it finds that work now (at most `loadLimit`, tools of connected servers included) join the turn's tool list with their real schemas from the next round, so the model calls them by name. They stay in the conversation's list for its later turns (`LoadedToolMemory`).
/// With `connect` (a provider that searches its tools itself) it adds no schema of its own choosing: it looks up skills, apps, command line tools and servers as text, and connects the ready servers a search matches.
/// Their tools join the list once, deferred, at the end, and the provider's search finds them from the next round.
public struct ToolSearchTool: Tool, ReadOnlyCall, ToolLoading {
    public let name = "find"
    public let description: String
    public let loader = ToolLoader()
    let catalog: CapabilityCatalog
    let deferred: [String: any Tool]
    let mcp: (@Sendable (String) async -> [any Tool])?
    let connect: (@Sendable ([String]) async -> [any Tool])?
    let trace: ToolTrace
    let results: ResultBudget

    static let loadLimit = 3
    /// Apps an empty search lists before it counts the rest.
    static let appLimit = 6
    private static let base = "Search what Rick can use on this Mac: more tools, skills, connected servers, installed apps and command line tools, and whether each works right now. The tools it finds are added to your tool list for the rest of the chat; then call them by name. Search before saying you cannot do something."
    private static let catalogOnly = "Catalog of skills, installed apps, command line tools and MCP servers (not tools), and whether each works right now. Empty lists skills first. A ready server a search matches is connected, and its tools can then be found with your own tool search."

    /// `manifest` lists the deferred tools, and is empty when none were deferred.
    public init(catalog: CapabilityCatalog, deferred: [any Tool], manifest: String = "", mcp: (@Sendable (String) async -> [any Tool])? = nil, trace: ToolTrace = ToolTrace(), results: ResultBudget = .fallback) {
        self.catalog = catalog; self.deferred = Dictionary(deferred.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first }); self.mcp = mcp; connect = nil; self.trace = trace; self.results = results
        description = manifest.isEmpty ? Self.base : Self.base + "\nMore tools, not in your tool list:\n" + manifest
    }

    /// The catalog lookup of a provider that searches the tools itself.
    public init(catalog: CapabilityCatalog, connect: @escaping @Sendable ([String]) async -> [any Tool], trace: ToolTrace = ToolTrace(), results: ResultBudget = .fallback) {
        self.catalog = catalog; deferred = [:]; mcp = nil; self.connect = connect; self.trace = trace; self.results = results
        description = Self.catalogOnly
    }

    /// Loads again, in the given order, the tools an earlier turn of the conversation loaded, so this turn lists them from its first round. A name nothing offers now is skipped. O(names).
    public func restore(_ names: [String]) async {
        for name in names {
            if let tool = deferred[name] { loader.load([tool]) }
            else if let mcp, let tool = await mcp(name).first(where: { $0.name == name }) { loader.load([tool]) }
        }
    }

    public func call(arguments: ToolSearchArguments) async throws -> String {
        try await trace.run(name, arguments.query, summary: { $0 }) {
            let page = catalog.search(arguments.query, kinds: Set(Capability.Kind.allCases.filter { connect == nil || $0 != .tool }), offset: arguments.offset ?? 0, appLimit: Self.appLimit)
            var found: [any Tool] = []
            if let connect {
                if !arguments.query.allSatisfy(\.isWhitespace) { found = await connect(page.matches.filter { $0.kind == .mcp && $0.status.isReady }.prefix(Self.loadLimit).map(\.name)) }
            } else {
                found = page.matches.filter { $0.kind == .tool && $0.status.isReady }.compactMap { deferred[$0.name] }.prefix(Self.loadLimit).map { $0 }
                if found.count < Self.loadLimit, let mcp { found += await mcp(arguments.query).prefix(Self.loadLimit - found.count) }
            }
            loader.load(found)
            var out = render(page)
            if !found.isEmpty { out += connect == nil ? "\nAdded to your tool list: " + found.map(\.name).joined(separator: ", ") + ". Call them directly." : "\nConnected. Search for these tools to use them: " + found.map(\.name).joined(separator: ", ") + "." }
            return out
        }
    }

    func render(_ page: CapabilityCatalog.Page) -> String {
        var out = "\(page.total) match\(page.total == 1 ? "" : "es"). Offset \(page.offset).\n"
        let limit = min(8_000, results.characters)
        var shown = 0
        for entry in page.matches {
            let line = "\n\(entry.kind.rawValue) \(entry.name): " + (entry.status.reason.map { "NOT WORKING, \($0). " } ?? "works now. ") + String(entry.summary.prefix(200))
            if shown > 0, out.utf8.count + line.utf8.count > limit { break }
            out += line + "\n"; shown += 1
        }
        if page.hiddenApps > 0, page.offset + shown >= page.total { out += "\n\(page.hiddenApps) more apps. Search by name to find one.\n" }
        return out + "\nNext offset: \(page.offset + shown). End: \(page.offset + shown >= page.total)."
    }
}
