import AppKit
import Foundation
import FoundationModels
import RChat
import RComputer
import RHome
import RToolsCore

@Generable public enum AutomationAction: String, Sendable { case script, dictionary, openURL }

@Generable public struct AutomationArguments: Sendable {
    public var action: AutomationAction
    @Guide(description: "script, dictionary: the app's bundle id, such as com.apple.Notes") public var app: String?
    @Guide(description: "script: AppleScript statements for that app (no tell block). No activate, no System Events, no keystrokes or clicks") public var script: String?
    @Guide(description: "openURL: a URL that an app handles, such as things:///add?title=Milk") public var url: String?
    @Guide(description: "Page offset from a more-available hint") public var offset: Int?
}

/// Reaches an app through its scripting verbs or URL scheme, with no UI and no focus change.
public struct AutomationTool: Tool, ReadOnlyCall {
    public let name = "automation"
    public let description = "An optional shortcut, never required: script runs AppleScript in an app, dictionary lists its verbs, openURL opens its URL scheme. Read dictionary before writing a script for an app you have not scripted. effect automation_not_granted: use the driver tools on that app."
    let gate: ToolGate
    let process: any ProcessRunning
    var locate: @Sendable (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    var open: @Sendable (URL) async throws -> Void = { try await BackgroundOpen.open($0) }
    var unsavedWindows: @Sendable (String) -> Int = UnsavedWork.windows
    var granted: @Sendable (String) -> Bool = AutomationConsent.isGranted
    var hasSheet: @Sendable (String) async -> Bool = OpenSheets.exist(bundleID:)

    /// script is left out: whether it only reads takes the app's dictionary, which a synchronous check cannot reach.
    public func isReadOnly(_ a: AutomationArguments) -> Bool { a.action == .dictionary }

    public func call(arguments a: AutomationArguments) async throws -> String {
        switch a.action {
        case .script:
            guard let app = a.app.nonEmpty, let script = a.script.nonEmpty else { return Self.reply(.refused, hint: "Provide app and script.") }
            if let reason = ScriptFilter.violation(script, app: app) { return Self.reply(.refused, reason == UIDriving.hint ? UIDriving.marker : "", hint: reason) }
            if let reason = Hardline.violation(tool: name, text: script) { return Self.reply(.refused, hint: "Blocked: Rick never does this (\(reason)). Nothing was changed.") }
            guard granted(app) else { return AutomationConsent.notGrantedReply(app) }
            if await hasSheet(app) { return Self.reply(.refused, hint: "\(app) has a sheet or dialog open, so it would not answer a script. " + UIDriving.documentHint(app)) }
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

    enum Effect: String { case done, refused, failed, appUnresponsive = "app_unresponsive" }

    /// An AppleEvent wait longer than this means the app is blocked, usually by a sheet or dialog, and waiting longer only wedges it further.
    static let appleEventSeconds = 10
    static let killGrace = Duration.seconds(2)

    static func unanswered(_ app: String, seconds: Int) -> String {
        reply(.appUnresponsive, hint: "\(app) did not answer AppleEvents in \(seconds) s; it may be blocked by a dialog or sheet, or a macOS permission prompt (Automation) may be waiting for the user to answer it. Do not retry scripts against it; use get_window_state to read its window, or tell the user.")
    }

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
        let wrapped = "tell application id \"\(app)\"\nwith timeout of \(Self.appleEventSeconds) seconds\n\(script)\nend timeout\nend tell"
        guard let result = try await attempt(ProcessSpec("/usr/bin/osascript", ["-e", wrapped], timeout: .seconds(Self.appleEventSeconds + 3), grace: Self.killGrace)) else { return Self.reply(.failed, hint: "Could not start osascript.") }
        if result.timedOut || result.output.contains("-1712") { return Self.unanswered(app, seconds: Self.appleEventSeconds) }
        guard result.status == 0 else {
            if result.output.contains("-1743") || result.output.contains("-1744") { return AutomationConsent.notGrantedReply(app) }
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
            return Self.reply(.failed, hint: "\(app) has no scripting dictionary, so it cannot be scripted. Try its URL scheme, or the driver tools.")
        }
        let rows = SdefSummary.rows(result.output)
        return rows.isEmpty ? Self.reply(.failed, hint: "\(app) has no scripting dictionary, so it cannot be scripted. Try its URL scheme, or the driver tools.")
                            : Self.reply(.done, Page.lines(rows, offset: offset, size: 80, limit: gate.window))
    }
}

/// UI driving through a script or a shell: it moves the user's real pointer and keyboard, which only the driver tools may do.
enum UIDriving {
    static let marker = "refused: use_driver_tools"
    static let hint = "UI clicks and keystrokes go through the driver tools. Use invoke_menu, click, type_text or press_key in run_steps instead."

    /// System Events with a UI verb, in AppleScript or JXA. `lowercased` text.
    static func scripting(_ lowercased: String) -> Bool {
        lowercased.contains(/system\s*events/) && lowercased.contains(/\b(click|keystroke|key\s*code|perform\s*action|ui\s*elements?|menu\s*bar\s*items?|set\s+frontmost|frontmost\s*=\s*true)/)
    }

    static func documentHint(_ app: String) -> String {
        "Use the driver tools for documents in \(app). To save into a folder, use the Save sheet: name field, then cmd+shift+G, type the folder path, Return, Save; then check the file exists."
    }

    /// `lowercased` osascript text that opens, creates, saves, closes or formats a document: AppleScript or JXA. Reads such as `count documents` or `name of window 1` do not match.
    private static func documentScripting(_ lowercased: String) -> Bool {
        lowercased.contains(/\b(?:save|close)\s+\(?(?:the\s+|front\s+|every\s+|all\s+)*(?:document|window|docs?)\b|\bsave\b[^\n]*\bin\s+(?:posix\s+)?(?:file|alias)\b|\bmake\s+new\s+(?:document|window)\b|\bopen\s+\(?\s*(?:posix\s+file|file|alias|document)\b|\bset\s+(?:(?!\bto\b)[\w ])+\bof\s+(?:the\s+|front\s+)?(?:document|text|paragraph|word|character)\b|\.(?:save|close)\s*\(|\.document\s*\(/)
    }

    nonisolated(unsafe) private static let openingFile = /(?:^|[;&|(`\n]|\bsudo|\bxargs|\/)\s*open\s+(?:-[a-z]+\s+)*-a\s+(?:"([^"]+)"|'([^']+)'|(\S+))\s+(?!-|\w+:\/\/)\S/.ignoresCase()

    nonisolated(unsafe) private static let namedApp = /\b(?:application|app)(?:\s+(?:id\s+)?|\()\\?"([^"\\]+)/.ignoresCase()

    /// The app a shell command opens, saves, closes or formats a document in (`that app` when it names none), or nil when it does no such thing. O(length).
    static func documents(inShell command: String) -> String? {
        if let match = command.firstMatch(of: openingFile) { return String(match.1 ?? match.2 ?? match.3 ?? "that app") }
        let text = command.lowercased()
        guard text.contains("osascript"), documentScripting(text) else { return nil }
        return command.firstMatch(of: namedApp).map { String($0.1) } ?? "that app"
    }

    /// An osascript command that drives the UI, or a mouse CLI in command position. O(length).
    static func shell(_ command: String) -> Bool {
        let text = command.lowercased()
        return text.contains(/(?:^|[;&|(`\n]|\bsudo|\bxargs|\/)\s*(?:cliclick|xdotool)\b/) || text.contains("osascript") && scripting(text)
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
        if UIDriving.scripting(raw) { return UIDriving.hint }
        if raw.contains("system events") || raw.contains("systemevents") { return "System Events is UI scripting. Use an app's own verbs (dictionary), or the driver tools." }
        guard let stripped = code(script) else { return "The script has an unterminated quote or comment, a \u{AB}raw code\u{BB}, a |name| escape or a stray symbol, so it cannot be checked. Write plain AppleScript." }
        if stripped.contains(/\b(activate|reopen|frontmost)\b/) { return "activate, reopen and frontmost bring the app forward. Script it in the background." }
        if stripped.contains(/\b(keystroke|click|ui\s+elements?|perform\s+action|key\s+(code|down|up))\b/) { return UIDriving.hint }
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
