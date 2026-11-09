import Foundation
import FoundationModels
import os
import RChat

/// Keeps as many tools in the prompt as their schemas allow and leaves the rest to be found by `find_tools`, so a small window is not spent on tools the turn never uses.
public enum ToolDeferral {
    /// Most used first. A tool not listed goes after these, in the order it was given.
    public static let priority = ["files", "web", "calendar", "reminders", "memory", "shell", "apps", "browse", "contacts", "clipboard", "shortcuts", "mail", "messages", "notify", "schedule", "timeline", "meeting_search", "chat_search", "brief", "sandbox"]

    /// Tools never deferred once the window reaches `SystemPrompt.planningFrom`: the model plans with them before it knows what else to look for. A smaller window cannot spare their tokens, so they wait behind `find_tools`.
    static let pinned: Set<String> = [UpdatePlanArguments.toolName]

    /// Tokens a tool costs in the prompt: its name, description and argument schema at 3.5 characters a token, the estimate the rest of Rick uses.
    static func cost(_ tool: any Tool) -> Int {
        let schema = (try? JSONEncoder().encode(tool.parameters).count) ?? 0
        return Int(Double(tool.name.utf8.count + tool.description.utf8.count + schema) / 3.5) + 1
    }

    /// Tools stay direct, in priority order, while their summed cost fits `budgetTokens`; the first that does not fit and all after it are deferred.
    /// Pinned tools come first and stay direct, and their cost counts against the budget; the built-in pins hold only when `contextTokens` reaches `SystemPrompt.planningFrom`.
    /// `pin` names more tools the turn needs now, such as the Time Travel tools once the conversation is about the past, at any window size. O(n log n) for n tools.
    public static func split(_ tools: [any Tool], budgetTokens: Int, contextTokens: Int = .max, pin: Set<String> = []) -> (direct: [any Tool], deferred: [any Tool]) {
        let rank = Dictionary(priority.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let pins = (contextTokens >= SystemPrompt.planningFrom ? pinned : []).union(pin)
        let always = tools.filter { pins.contains($0.name) }
        let ordered = tools.enumerated().filter { !pins.contains($0.element.name) }.sorted { (rank[$0.element.name] ?? priority.count, $0.offset) < (rank[$1.element.name] ?? priority.count, $1.offset) }.map(\.element)
        var spent = always.reduce(0) { $0 + cost($1) }, cut = ordered.count
        for (index, tool) in ordered.enumerated() {
            spent += cost(tool)
            if spent > budgetTokens { cut = index; break }
        }
        return (always + Array(ordered[..<cut]), Array(ordered[cut...]))
    }
}

/// The deferred tools one turn's `find_tools` has shown, which are the only ones `use_tool` will run that turn.
public final class FoundTools: Sendable {
    private let names = OSAllocatedUnfairLock(initialState: Set<String>())
    public init() {}
    func add(_ name: String) { names.withLock { _ = $0.insert(name) } }
    func contains(_ name: String) -> Bool { names.withLock { $0.contains(name) } }
}

@Generable public struct FindToolsArguments: Sendable {
    @Guide(description: "What you want to do or the thing to work with, in a few words, for example: send an email, calendar, installed apps. Empty lists what is available.") public var query: String
    @Guide(description: "Where to continue a long list. Use the next offset a previous result gave. Omit to start.") public var offset: Int?
}

/// Searches the capability catalog: tools not sent this turn, skills, MCP servers, installed apps and command line tools, each with whether it works now.
/// For a tool that is not sent it also gives the argument schema, so `use_tool` can be called right after.
public struct FindToolsTool: Tool {
    public let name = "find_tools"
    public let description = "Search what Rick can use on this Mac: more tools, skills, connected servers, installed apps and command line tools, and whether each works right now. Search before saying you cannot do something."
    let catalog: CapabilityCatalog
    let deferred: [String: any Tool]
    let trace: ToolTrace
    let results: ResultBudget
    let found: FoundTools

    public init(catalog: CapabilityCatalog, deferred: [any Tool], trace: ToolTrace = ToolTrace(), results: ResultBudget = .fallback, found: FoundTools = FoundTools()) {
        self.catalog = catalog; self.deferred = Dictionary(deferred.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first }); self.trace = trace; self.results = results; self.found = found
    }

    public func call(arguments: FindToolsArguments) async throws -> String {
        try await trace.run(name, arguments.query, summary: { $0 }) { render(catalog.search(arguments.query, offset: arguments.offset ?? 0)) }
    }

    func render(_ page: CapabilityCatalog.Page) -> String {
        var out = "\(page.total) match\(page.total == 1 ? "" : "es"). Offset \(page.offset).\n"
        let limit = min(8_000, results.characters)
        var shown = 0
        for entry in page.matches {
            var offered: String?
            var line = "\n\(entry.kind.rawValue) \(entry.name): " + (entry.status.reason.map { "NOT WORKING, \($0). " } ?? "works now. ") + String(entry.summary.prefix(200))
            if entry.kind == .tool, entry.status.isReady, let tool = deferred[entry.name] {
                line += "\nuse with use_tool, arguments schema: " + ((try? JSONEncoder().encode(tool.parameters)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}")
                offered = entry.name
            }
            if shown > 0, out.utf8.count + line.utf8.count > limit { break }
            out += line + "\n"; shown += 1
            if let offered { found.add(offered) }
        }
        return out + "\nNext offset: \(page.offset + shown). End: \(page.offset + shown >= page.total)."
    }
}

@Generable public struct UseToolArguments: Sendable {
    @Guide(description: "Exact tool name from find_tools") public var tool: String
    @Guide(description: "JSON object text with the tool's arguments, for example {\"action\":\"list\"}. No Markdown or extra quoting.") public var argumentsJSON: String
}

/// Runs a tool that was not sent this turn and that this turn's `find_tools` showed. The tool is the same object with the same gate, so a change still asks the user and is audited as before.
public struct UseToolTool: Tool {
    public let name = "use_tool"
    public let description = "Run a tool that find_tools showed you. Not for tools already in your tool list."
    let catalog: CapabilityCatalog
    let deferred: [String: any Tool]
    let found: FoundTools

    public init(catalog: CapabilityCatalog, deferred: [any Tool], found: FoundTools = FoundTools()) {
        self.catalog = catalog; self.deferred = Dictionary(deferred.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first }); self.found = found
    }

    public func call(arguments: UseToolArguments) async throws -> PictureResult {
        guard let tool = deferred[arguments.tool] else {
            if catalog.entry(.tool, arguments.tool) != nil { throw ChatError.invalidRequest("\(arguments.tool) is already in your tool list. Call it directly, not through use_tool.") }
            throw ChatError.invalidRequest("No tool named \(arguments.tool) can be used this way. Search with find_tools.")
        }
        if let reason = catalog.entry(.tool, arguments.tool)?.status.reason { throw ChatError.invalidRequest("\(arguments.tool) is not working right now: \(reason). Tell the user.") }
        guard found.contains(arguments.tool) else { throw ChatError.invalidRequest("Run find_tools for \(arguments.tool) first, then use_tool with the schema it shows.") }
        return try await Self.invoke(tool, arguments.argumentsJSON)
    }

    private static func invoke<T: Tool>(_ tool: T, _ json: String) async throws -> PictureResult {
        let content: GeneratedContent
        do { content = try GeneratedContent(json: json.isEmpty ? "{}" : json) }
        catch { throw ChatError.invalidRequest("argumentsJSON is not valid JSON.") }
        let input: T.Arguments
        do { input = try T.Arguments(content) }
        catch { throw ChatError.invalidRequest("The arguments do not match \(tool.name)'s schema. Search with find_tools to see it.") }
        let output = try await tool.call(arguments: input)
        return (output as? PictureResult) ?? PictureResult((output as? String) ?? String(describing: output))
    }
}
