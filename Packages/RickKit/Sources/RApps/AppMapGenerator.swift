import Foundation
import RTools

/// Turns a probe into a model prompt and the model's reply into a validated map. Knows nothing about which model answers.
public struct AppMapGenerator: Sendable {
    let validator: AppMapValidator
    public init(validator: AppMapValidator = AppMapValidator()) { self.validator = validator }

    /// System rules and the probe findings as one text. `maxChars` bounds the dictionary and CLI help sections so a small context window still fits.
    public func prompt(for report: ProbeReport, maxChars: Int = 30_000) -> String {
        let dictionary = report.dictionary(budget: min(AppProbe.dictionaryBudget, maxChars * 4 / 5))
        var text = """
        You design a command-line interface for the Mac app "\(report.appName)" (bundle id \(report.channels.scriptable ? "" : "")\(report.bundleID), version \(report.appVersion)).
        The real app does all the work. You only write a typed command map that Rick runs for the user. Reply with ONE JSON object and nothing else.

        Schema:
        {"summary": "what the app is for, 1-2 sentences",
         "useWhen": ["short goal or situation where this app helps", "..."],
         "groups": [{"name": "kebab-noun", "summary": "...", "commands": [
           {"name": "kebab-case-verb-noun", "summary": "one line", "risk": "read|write|destructive",
            "args": [{"name": "snake_case", "type": "string|integer|number|boolean|enum|path|date", "required": true, "summary": "...", "choices": ["only for enum"]}],
            "backend": BACKEND}]}]}

        BACKEND is exactly one of:
        {"kind": "appleScript", "source": "on run argv\\n  tell application id \\"\(report.bundleID)\\"\\n    return name of front window\\n  end tell\\nend run"}
          Rules: the handler is `on run argv`. Read arguments ONLY as `item N of argv`, N counting from 1 in declared arg order; an optional arg that was not given arrives as "". Never build script text from values. Target only `tell application id "\(report.bundleID)"`. Never use System Events, do shell script, run script, keystroke, click, activate, or dialogs. Use only words from the scripting dictionary below plus plain AppleScript grammar (set, to, of, if, repeat, return, make new, delete, move, duplicate, count, exists, current date, text item delimiters set outside the tell block, and similar), and no other application. Give each of your own variables a value with set ... to, repeat with or copy ... to before you use it, and never name one after a command. Return the useful result as text.
        {"kind": "urlScheme", "template": "scheme:///path?key={arg_name}"}
          Rules: only a scheme listed below. Each {placeholder} is a declared arg and is percent-encoded for you.
        {"kind": "cli", "executable": "/full/path/inside/the/app", "argv": ["subcommand", "--flag={arg_name}", "{other_arg}"]}
          Rules: executable inside the app bundle. Each argv element is a literal, exactly {arg}, or --flag={arg}. No shell, no joined placeholders.

        Principles:
        - Commands are grouped by noun (for example tracks, playlists, player). Names are short kebab-case, verb first.
        - Cover the basics first, for every main noun: list, search, read, create, update, move, delete. Then the other verbs a person would actually ask for.
        - Prefer one command per user intent over mirroring every dictionary entry.
        - risk is read when nothing changes, write when it changes data and can be undone, destructive when it deletes, sends, quits, overwrites or cannot be undone.
        - Every arg used by a backend must be declared; every declared arg should be used. Use enum with choices when the values are a fixed list.
        - Use only what is shown below. Do not invent classes, properties, schemes or paths.

        Findings
        Scriptable: \(report.channels.scriptable ? "yes" : "no")
        URL schemes: \(report.channels.urlSchemes.isEmpty ? "none" : report.channels.urlSchemes.joined(separator: ", "))
        """
        if !report.clis.isEmpty {
            text += "\nBundled executables (use only these paths):"
            for cli in report.clis { text += "\n- \(cli.path)" + (cli.help.map { "\n  --help:\n" + $0.clipped(maxChars / 8).split(separator: "\n", omittingEmptySubsequences: false).map { "  " + $0 }.joined(separator: "\n") } ?? "") }
        }
        if !report.channels.pathLinks.isEmpty { text += "\nPATH links into the app: " + report.channels.pathLinks.joined(separator: ", ") }
        if !dictionary.text.isEmpty {
            text += "\n\nScripting dictionary" + (dictionary.truncated ? " (trimmed to fit)" : "") + ":\n" + dictionary.text
        }
        return text
    }

    public func repairPrompt(issues: [String]) -> String {
        "The map above had these problems. Commands with a problem were dropped.\n- " + issues.prefix(30).joined(separator: "\n- ")
            + "\nReturn the complete corrected JSON object with the same schema. Fix the listed commands, keep the good ones, and add replacements for what was dropped. JSON only."
    }

    /// Reads the JSON out of a model reply (code fences and prose around it are tolerated), then validates. Throws when nothing valid remains.
    public func parse(_ modelText: String, report: ProbeReport, appURL: URL) async throws -> AppMapValidation {
        struct Draft: Decodable { var summary: String?; var useWhen: [String]?; var groups: [CommandGroup] }
        guard let start = modelText.firstIndex(of: "{"), let end = modelText.lastIndex(of: "}"), start < end else { throw AppsError.badModelReply("no JSON object found") }
        let draft: Draft
        do { draft = try JSONDecoder().decode(Draft.self, from: Data(modelText[start...end].utf8)) }
        catch { throw AppsError.badModelReply("JSON did not match the schema (\(Self.detail(error)))") }
        let map = AppMap(bundleID: report.bundleID, appName: report.appName, appVersion: report.appVersion, summary: draft.summary ?? "", useWhen: draft.useWhen ?? [], groups: draft.groups)
        return try await validator.validate(map, appURL: appURL, terms: ScriptTerms(suites: report.suites))
    }

    /// One attempt, then one repair if there were issues or the reply was unusable. The better result (more commands) wins.
    /// `ask` gets the full prompt text and returns the model's reply.
    public func generate(report: ProbeReport, appURL: URL, maxChars: Int = 30_000, ask: @Sendable (String) async throws -> String) async throws -> AppMapValidation {
        let first = prompt(for: report, maxChars: maxChars)
        let reply = try await ask(first)
        var firstResult: AppMapValidation?, firstProblems: [String]
        do { let result = try await parse(reply, report: report, appURL: appURL); firstResult = result; firstProblems = result.issues }
        catch { firstProblems = [(error as? AppsError)?.errorDescription ?? error.localizedDescription] }
        if let firstResult, firstProblems.isEmpty { return firstResult }
        try Task.checkCancellation()
        let again: AppMapValidation?
        do { again = try await parse(try await ask(first + "\n\nYour previous reply:\n" + reply.clipped(12_000) + "\n\n" + repairPrompt(issues: firstProblems)), report: report, appURL: appURL) }
        catch is CancellationError { throw CancellationError() }
        catch { again = nil }
        if let again, again.map.commands.count >= (firstResult?.map.commands.count ?? 0) { return again }
        if let firstResult { return firstResult }
        throw AppsError.noValidCommands(firstProblems)
    }

    private static func detail(_ error: any Error) -> String {
        guard let error = error as? DecodingError else { return error.localizedDescription }
        switch error {
        case .keyNotFound(let key, _): return "missing \(key.stringValue)"
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
            return (context.codingPath.map(\.stringValue) + [context.debugDescription]).joined(separator: ": ")
        @unknown default: return "decode error"
        }
    }
}
