import AppKit
import Foundation
import FoundationModels
import RChat
import RComputer
import RHome

@Generable public enum AutomationAction: String, Sendable { case script, dictionary, openURL }

@Generable public struct AutomationArguments: Sendable {
    public var action: AutomationAction
    @Guide(description: "script, dictionary: the app's bundle id, such as com.apple.Notes") public var app: String?
    @Guide(description: "script: AppleScript statements for that app (no tell block). No activate, no System Events, no keystrokes or clicks") public var script: String?
    @Guide(description: "openURL: a URL that an app handles, such as things:///add?title=Milk") public var url: String?
    @Guide(description: "Page offset from a more-available hint") public var offset: Int?
}

/// Rung 1 of the ladder: reach an app through its scripting verbs or URL scheme, with no UI and no focus change.
public struct AutomationTool: Tool, ReadOnlyCall {
    public let name = "automation"
    public let description = "Try before UI: script runs AppleScript in an app, dictionary lists its verbs, openURL opens its URL scheme. Asks unless read-only."
    let gate: ToolGate
    let process: any ProcessRunning
    var locate: @Sendable (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    var open: @Sendable (URL) async throws -> Void = { try await BackgroundOpen.open($0) }
    var unsavedWindows: @Sendable (String) -> Int = UnsavedWork.windows

    /// script is left out: whether it only reads takes the app's dictionary, which a synchronous check cannot reach.
    public func isReadOnly(_ a: AutomationArguments) -> Bool { a.action == .dictionary }

    public func call(arguments a: AutomationArguments) async throws -> String {
        switch a.action {
        case .script:
            guard let app = a.app.nonEmpty, let script = a.script.nonEmpty else { return Self.reply(.refused, hint: "Provide app and script.") }
            if let reason = ScriptFilter.violation(script, app: app) { return Self.reply(.refused, hint: reason) }
            if let reason = Hardline.violation(tool: name, text: script) { return Self.reply(.refused, hint: "Blocked: Rick never does this (\(reason)). Nothing was changed.") }
            return try await gate.run(name, "script", app, ask: {
                let always = await alwaysAsk(script, app: app)
                return await readsOnly(script, app: app) && always == nil ? nil : Ask("Run AppleScript in \(app):\n" + Page.clip(script, 600), .system, alwaysAsk: always)
            }, scope: { app }) { try await runScript(script, app: app) }
        case .dictionary:
            guard let app = a.app.nonEmpty else { return Self.reply(.refused, hint: "Provide app.") }
            return try await gate.run(name, "dictionary", app, ask: { nil }) { try await dictionary(app, offset: a.offset) }
        case .openURL:
            guard let url = a.url.nonEmpty.flatMap(URL.init(string:)), let scheme = url.scheme?.lowercased() else { return Self.reply(.refused, hint: "Provide a URL with a scheme.") }
            guard !Self.blockedSchemes.contains(scheme) else { return Self.reply(.refused, hint: "\(scheme): links are not opened. Files and scripts have their own tools.") }
            return try await gate.run(name, "openURL", url.absoluteString, ask: {
                Ask("Open \(Page.clip(url.absoluteString, 300)) without bringing its app forward", ["http", "https", "mailto", "tel", "facetime", "maps"].contains(scheme) ? .reversibleWrite : .externalEffect)
            }) {
                do { try await open(url); return Self.reply(.done, "Opened in the background.") }
                catch { return Self.reply(.failed, hint: "No app handled \(scheme): or it refused. \(error.localizedDescription)") }
            }
        }
    }

    static let blockedSchemes: Set<String> = ["file", "javascript", "data", "vbscript"]

    enum Effect: String { case done, refused, failed }

    static func reply(_ effect: Effect, _ body: String = "", hint: String? = nil) -> String {
        (["effect: \(effect.rawValue)"] + (hint.map { ["hint: \($0)"] } ?? []) + (body.isEmpty ? [] : [body])).joined(separator: "\n")
    }

    private static let quits = NSRegularExpression.constant(#"(?:^|[\s;(])quit(?:\s|$|;)"#, options: [.caseInsensitive, .anchorsMatchLines])
    private static let manyItems = NSRegularExpression.constant(#"\b(?:delete|move)\b[^\n]*\b(?:every|items|files|folders|entire contents|whose)\b|\b(?:delete|move)\s+(?:the\s+)?selection\b|\brepeat\b[\s\S]*\b(?:delete|move)\b"#, options: [.caseInsensitive])

    /// Why this script asks even on Auto: a password manager or bank, quitting an app with unsaved work, or deleting many items in Finder, whose count a script does not show.
    @MainActor private func alwaysAsk(_ script: String, app: String) -> String? {
        if let reason = SensitiveAppList(extra: gate.approver.sensitiveApps).alwaysAskReason(bundleID: app, name: app) { return reason + ": " + app }
        if Self.quits.hasMatch(in: script), unsavedWindows(app) > 0 { return "Quits \(app) with unsaved changes" }
        if app.caseInsensitiveCompare("com.apple.finder") == .orderedSame, Self.manyItems.hasMatch(in: script) { return "Deletes many items in Finder, outside your workspace" }
        return nil
    }

    private func readsOnly(_ script: String, app: String) async -> Bool {
        guard ScriptFilter.readLines(script) else { return false }
        var terms = ScriptTerms.none
        if let url = locate(app), let found = await SdefTermsCache.shared.terms(of: url, process: process) { terms = found }
        return ScriptFilter.readsOnly(script, app: app, terms: terms)
    }

    private func runScript(_ script: String, app: String) async throws -> String {
        ComputerTrace.focus("AutomationTool osascript (no activate)", detail: app)
        let wrapped = "tell application id \"\(app)\"\n\(script)\nend tell"
        guard let result = try await attempt(ProcessSpec("/usr/bin/osascript", ["-e", wrapped], timeout: .seconds(30))) else { return Self.reply(.failed, hint: "Could not start osascript.") }
        if result.timedOut { return Self.reply(.failed, hint: "\(app) did not answer in 30 s.") }
        guard result.status == 0 else {
            if result.output.contains("-1743") || result.output.contains("-1744") {
                return Self.reply(.refused, hint: "Rick is not allowed to control \(app). Enable it in System Settings > Privacy & Security > Automation, then try again.")
            }
            return Self.reply(.failed, hint: Page.clip(result.output.nonEmpty ?? "exit \(result.status)", 300))
        }
        return Self.reply(.done, Page.text(result.output.trimmingCharacters(in: .whitespacesAndNewlines), offset: nil, limit: gate.window))
    }

    /// Nil when the process could not start. A stopped turn still stops.
    private func attempt(_ spec: ProcessSpec) async throws -> ProcessResult? {
        do { return try await process.run(spec) }
        catch is CancellationError { throw CancellationError() }
        catch { return nil }
    }

    private func dictionary(_ app: String, offset: Int?) async throws -> String {
        guard let path = locate(app)?.path else { return Self.reply(.failed, hint: "No installed app has bundle id \(app).") }
        guard let result = try await attempt(ProcessSpec("/usr/bin/sdef", [path], timeout: .seconds(20), maxBytes: 4_000_000)), result.status == 0 else {
            return Self.reply(.failed, hint: "\(app) has no scripting dictionary, so it cannot be scripted. Try its URL scheme, or computer.")
        }
        let rows = SdefSummary.rows(result.output)
        return rows.isEmpty ? Self.reply(.failed, hint: "\(app) has no scripting dictionary, so it cannot be scripted. Try its URL scheme, or computer.")
                            : Self.reply(.done, Page.lines(rows, offset: offset, size: 80, limit: gate.window))
    }
}

/// What makes a script UI driving or a way around the guard. Best effort: the first line of defence is that the user sees and approves the script.
/// Everything is decided on `AppleScriptLexer` tokens, so a quote inside a comment or a comment inside a quote cannot hide code.
public enum ScriptFilter {
    /// The script as lowercase words with comments dropped and strings reduced to `""`, so a word inside text the script only stores does not count. Nil when the script cannot be read safely.
    public static func code(_ script: String) -> String? { AppleScriptLexer.code(script) }

    static var fileAccess: some RegexComponent { /\b(posix\s+(file|path)|alias|path\s+to|info\s+for|list\s+(folder|disk)|using\s+terms\s+from|(get|set)\s+eof|open\s+for\s+access|close\s+access|read\s+(file|alias|posix)|store\s+script|system\s+attribute|current\s+application|use\s+(framework|scripting))\b/ }

    public static func violation(_ script: String, app: String) -> String? {
        let raw = (script + " " + app).lowercased()
        if raw.contains("system events") || raw.contains("systemevents") { return "System Events is UI scripting. Use an app's own verbs (dictionary), or computer." }
        guard let stripped = code(script) else { return "The script has an unterminated quote or comment, a \u{AB}raw code\u{BB}, a |name| escape or a stray symbol, so it cannot be checked. Write plain AppleScript." }
        if stripped.contains(/\b(activate|reopen|frontmost)\b/) { return "activate, reopen and frontmost bring the app forward. Script it in the background." }
        if stripped.contains(/\b(keystroke|click|ui\s+elements?|perform\s+action|key\s+(code|down|up))\b/) { return "Keystrokes and clicks are UI driving. Use computer." }
        if stripped.contains(/\b(do\s+shell\s+script|run\s+script|load\s+script)\b/) { return "Nested scripts and shell escapes are not allowed. Use shell for shell work." }
        if stripped.contains(fileAccess) { return "File access, paths, frameworks and the current application are not allowed in a script. Use files for file work." }
        return nil
    }

    /// True when every line starts with a read verb: get, return, count or exists.
    static func readLines(_ script: String) -> Bool {
        guard let tokens = AppleScriptLexer.tokens(script) else { return false }
        let lines = tokens.split(separator: .newline)
        return !lines.isEmpty && lines.allSatisfy { line in
            if case .word(let verb) = line[line.startIndex] { return ["get", "return", "count", "exists"].contains(verb) }
            return false
        }
    }

    /// True when the script only reads: every line starts with a read verb, no violation, and every word is AppleScript grammar for reading or a noun of the app's dictionary (`terms`).
    /// A verb the dictionary defines is never a noun, so `get (delete note 1)` is not a read. Anything unfamiliar asks.
    static func readsOnly(_ script: String, app: String, terms: ScriptTerms = .none) -> Bool {
        guard readLines(script), violation(script, app: app) == nil, let tokens = AppleScriptLexer.tokens(script) else { return false }
        return terms.problems(tokens, bundleID: nil).isEmpty
    }
}

/// An app's scripting dictionary cut down to names, so the model can find verbs without the whole XML.
enum SdefSummary {
    private static let classish: Set<String> = ["class", "class-extension", "record-type"]

    /// One row per command and per class, commands first. O(length of xml).
    static func rows(_ xml: String) -> [String] {
        var entries: [(kind: String, name: String, members: [String])] = []
        for match in xml.matches(of: /<(command|event|class|class-extension|record-type|property|parameter)\s[^>]*?\bname="([^"]*)"/) {
            let kind = String(match.1), name = String(match.2)
            if kind == "property" || kind == "parameter" {
                if let last = entries.last, kind == "property" ? classish.contains(last.kind) : !classish.contains(last.kind) { entries[entries.count - 1].members.append(name) }
            } else {
                entries.append((kind, name, []))
            }
        }
        let rows = entries.map { "\(classish.contains($0.kind) ? "class" : "command") \($0.name)" + ($0.members.isEmpty ? "" : ": " + $0.members.prefix(12).joined(separator: ", ")) }
        return rows.filter { $0.hasPrefix("command") } + rows.filter { $0.hasPrefix("class") }
    }
}
