import Foundation
import FoundationModels
import os
import RChat
import RHome
import RMCP

/// Which tools a window sends in full and which wait behind `find_tools`. The split reads only the window and the tools, never the message, so every turn of a conversation lists the same bytes and the prompt cache holds.
public enum ToolDeferral {
    /// Most used first, so a window keeps the longest run of these that its budget pays for. A tool not listed goes after these, in the order it was given.
    public static let priority = ["files", "system", "web", "calendar", "schedule", "memory", "contacts", "personal", "brief", "notify", "messages", "mail", "task", "shell", "computer", "screen_context", "desktop_worker", "apps", "app", "browse", "clipboard", "shortcuts", "meeting_search", "chat_search", "reminders",
                                  "settings", "models", "connections", "memory_edit", "meetings", "board", "walkthrough"]

    /// Tools never deferred, at any window: the model plans with them before it knows what else to look for.
    static let pinned: Set<String> = [UpdatePlanArguments.toolName, "keep"]

    /// Tools never deferred once the window reaches `SystemPrompt.planningFrom`. A smaller window cannot spare their tokens, so they wait behind `find_tools`.
    static let pinnedFromPlanning: Set<String> = ["resolve"]

    /// Tokens a tool costs in the prompt: its name, description and argument schema, estimated from characters. The schema is encoded once per distinct tool, not once per call.
    static func cost(_ tool: any Tool) -> Int {
        Int(RickLimits.Tokens.tokens(characters: Double(tool.name.utf8.count + tool.description.utf8.count + ToolSchema.bytes(of: tool)))) + 1
    }

    /// The split for a window: what `RickLimits.Context.tools` pays for on top of the pinned tools, which are the plan tool at every window and the planning tools from `SystemPrompt.planningFrom`.
    /// The pinned tools are paid for outside that share, so adding one never pushes a daily tool behind `find_tools`.
    public static func split(_ tools: [any Tool], window: Int) -> (direct: [any Tool], deferred: [any Tool]) {
        let planning = window >= SystemPrompt.planningFrom
        let held = heldNames(planning: planning)
        let pinnedTokens = tools.filter { held.contains($0.name) }.reduce(0) { $0 + cost($1) }
        return split(tools, budgetTokens: RickLimits.Context.tools(window: window) + pinnedTokens, planning: planning)
    }

    private static func heldNames(planning: Bool) -> Set<String> { planning ? pinned.union(pinnedFromPlanning) : pinned }

    /// Tools stay direct, in priority order, while their summed cost fits `budgetTokens`; one that does not fit is deferred and a cheaper one after it can still take the room.
    /// The pinned tools come first and stay direct, and their cost counts against the budget; `planning` adds the planning tools to them. O(n log n) for n tools: one sort, then one pass.
    public static func split(_ tools: [any Tool], budgetTokens: Int, planning: Bool = false) -> (direct: [any Tool], deferred: [any Tool]) {
        let rank = Dictionary(priority.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let held = heldNames(planning: planning)
        let always = tools.filter { held.contains($0.name) }
        let ordered = tools.enumerated().filter { !held.contains($0.element.name) }.sorted { (rank[$0.element.name] ?? priority.count, $0.offset) < (rank[$1.element.name] ?? priority.count, $1.offset) }.map(\.element)
        let span = Perf.begin(.turnDefer, "tools=\(tools.count)")
        defer { Perf.end(span) }
        var spent = always.reduce(0) { $0 + cost($1) }
        var direct = always, deferred: [any Tool] = []
        for tool in ordered {
            let next = spent + cost(tool)
            if next <= budgetTokens { spent = next; direct.append(tool) } else { deferred.append(tool) }
        }
        return (direct, deferred)
    }

    /// What the deferred names may take in the bridge: 5% of the window, at most 4,000 tokens. Measured: no (the Hermes agent's tool search budget).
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

/// `find_tools` and `use_tool` for one window: the split, the bridge that reaches what it deferred, and the catalog both search.
public enum ToolBridge {
    /// `tools` is split by `ToolDeferral.split(_:window:)`; `always` is listed after the direct tools whatever the window, and `catalog` indexes every tool, direct and deferred.
    /// `use_tool` exists only when something was deferred, and `find_tools` carries the deferred names so a model can call one by name.
    public static func list(_ tools: [any Tool], window: Int, always: [any Tool] = [], trace: ToolTrace = ToolTrace(), results: ResultBudget = .fallback, catalog: ([any Tool]) -> CapabilityCatalog) -> (tools: [any Tool], catalog: CapabilityCatalog) {
        let split = ToolDeferral.split(tools, window: window)
        let direct = split.direct + always
        let building = Perf.begin(.turnCatalog)
        let indexed = catalog(direct + split.deferred)
        Perf.end(building, "tools=\(direct.count + split.deferred.count)")
        var listed = direct
        listed.append(FindToolsTool(catalog: indexed, deferred: split.deferred, manifest: ToolDeferral.manifest(of: split.deferred, tokens: ToolDeferral.manifestTokens(window: window)), trace: trace, results: results))
        if !split.deferred.isEmpty { listed.append(UseToolTool(catalog: indexed, deferred: RecoveringTools.wrap(split.deferred))) }
        return (listed, indexed)
    }
}

@Generable public struct FindToolsArguments: Sendable {
    @Guide(description: "What you want to do or the thing to work with, in a few words, for example: send an email, calendar, installed apps. Empty lists what is available.") public var query: String
    @Guide(description: "Where to continue a long list. Use the next offset a previous result gave. Omit to start.") public var offset: Int?
}

/// Searches the capability catalog: tools not sent this turn, skills, MCP servers, installed apps and command line tools, each with whether it works now.
/// For a tool that is not sent it also gives the argument schema, so `use_tool` can be called right after.
public struct FindToolsTool: Tool, ReadOnlyCall {
    public let name = "find_tools"
    public let description: String
    let catalog: CapabilityCatalog
    let deferred: [String: any Tool]
    let trace: ToolTrace
    let results: ResultBudget

    private static let base = "Search what Rick can use on this Mac: more tools, skills, connected servers, installed apps and command line tools, and whether each works right now. Search before saying you cannot do something."

    /// `manifest` lists the deferred tools, and is empty when none were deferred.
    public init(catalog: CapabilityCatalog, deferred: [any Tool], manifest: String = "", trace: ToolTrace = ToolTrace(), results: ResultBudget = .fallback) {
        self.catalog = catalog; self.deferred = Dictionary(deferred.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first }); self.trace = trace; self.results = results
        description = manifest.isEmpty ? Self.base : Self.base + "\nMore tools, not in your tool list. Call one by its name; search to see its arguments:\n" + manifest
    }

    public func call(arguments: FindToolsArguments) async throws -> String {
        try await trace.run(name, arguments.query, summary: { $0 }) { render(catalog.search(arguments.query, offset: arguments.offset ?? 0)) }
    }

    func render(_ page: CapabilityCatalog.Page) -> String {
        var out = "\(page.total) match\(page.total == 1 ? "" : "es"). Offset \(page.offset).\n"
        let limit = min(8_000, results.characters)
        var shown = 0
        for entry in page.matches {
            var line = "\n\(entry.kind.rawValue) \(entry.name): " + (entry.status.reason.map { "NOT WORKING, \($0). " } ?? "works now. ") + String(entry.summary.prefix(200))
            if entry.kind == .tool, entry.status.isReady, let tool = deferred[entry.name] {
                let schema = ToolSchema.json(of: tool)
                line += "\nuse with use_tool, arguments schema: " + (schema.isEmpty ? "{}" : schema)
            }
            if shown > 0, out.utf8.count + line.utf8.count > limit { break }
            out += line + "\n"; shown += 1
        }
        return out + "\nNext offset: \(page.offset + shown). End: \(page.offset + shown >= page.total)."
    }
}

@Generable public struct UseToolArguments: Sendable {
    @Guide(description: "Exact tool name from find_tools") public var tool: String
    @Guide(description: "JSON object text with the tool's arguments, for example {\"action\":\"list\"}. No Markdown or extra quoting.") public var argumentsJSON: String
}

/// Runs a tool that was not sent this turn. The model reaches it by calling `use_tool`, or by calling the tool's own name, which the turn loop routes here.
/// The tool is the same object with the same gate, so a change still asks the user and is audited as before.
public struct UseToolTool: Tool {
    public let name = "use_tool"
    public let description = "Run a tool from the find_tools list by its exact name. Not for tools already in your tool list."
    let catalog: CapabilityCatalog
    let deferred: [String: any Tool]

    public init(catalog: CapabilityCatalog, deferred: [any Tool]) {
        self.catalog = catalog; self.deferred = Dictionary(deferred.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    }

    public func call(arguments: UseToolArguments) async throws -> PictureResult {
        let asked = arguments.tool.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let tool = deferred[asked] ?? deferred.first(where: { $0.key.caseInsensitiveCompare(asked) == .orderedSame })?.value else {
            let known = catalog.entries.filter { $0.kind == .tool }.map(\.name)
            if known.contains(asked) { throw ChatError.invalidRequest("\(asked) is already in your tool list. Call it directly, not through use_tool.") }
            throw ChatError.invalidRequest(ToolNames.unknown(asked, among: known) + (asked.isEmpty ? "" : " Search with find_tools."))
        }
        if let reason = catalog.entry(.tool, tool.name)?.status.reason { throw ChatError.invalidRequest("\(tool.name) is not working right now: \(reason). Tell the user.") }
        return try await Self.invoke(tool, arguments.argumentsJSON)
    }

    private static func invoke<T: Tool>(_ tool: T, _ json: String) async throws -> PictureResult {
        let content: GeneratedContent
        do { content = try GeneratedContent(json: json.isEmpty ? "{}" : json) }
        catch { throw ChatError.invalidRequest("argumentsJSON is not valid JSON.") }
        let input: T.Arguments
        do { input = try T.Arguments(content) }
        catch { throw ChatError.invalidRequest("The arguments do not match \(tool.name)'s schema: \(ToolSchema.json(of: tool).brief(3_000))") }
        let output = try await tool.call(arguments: input)
        return (output as? PictureResult) ?? PictureResult((output as? String) ?? String(describing: output))
    }
}

extension UseToolTool: ReadOnlyCall {
    public func isReadOnly(_ arguments: UseToolArguments) -> Bool {
        guard let tool = deferred[arguments.tool], let content = try? GeneratedContent(json: arguments.argumentsJSON.isEmpty ? "{}" : arguments.argumentsJSON) else { return false }
        return RepeatTolerance.reads(tool, content)
    }
}

extension UseToolTool: RepeatTolerant {
    public func toleratesRepeat(_ arguments: UseToolArguments) -> Bool {
        guard let tool = deferred[arguments.tool], let content = try? GeneratedContent(json: arguments.argumentsJSON.isEmpty ? "{}" : arguments.argumentsJSON) else { return false }
        return RepeatTolerance.allows(tool, content)
    }
}
