import Foundation

/// `rick app list | APP [COMMAND] [--help] [--OPTION VALUE ...] [--json]`: the app CLIs, sent to the engine's `app` tool.
/// Options are the command's own, so they are not part of the fixed flag set. `--OPTION` with no value after it means true; put a value that starts with `--` after `=`.
/// `--OPTION VALUE` is a pair only after APP and COMMAND are both given, so a switch never swallows a later word; before that, write `--OPTION=VALUE`.
/// An app named like a host word (start, stop, status, login) is reached as `id:BUNDLE_ID`, which also matches only a bundle id.
struct AppInvocation: Equatable {
    enum Kind: Equatable {
        case list
        case help(app: String, command: String?)
        case run(app: String, command: String, options: [String: String])
    }

    static let lifecycle: Set<String> = ["start", "stop", "status", "login"]
    static let usage = "Usage: rick app list | rick app APP|id:BUNDLE_ID [COMMAND] [--help] [--OPTION VALUE ...] [--json]. Before COMMAND, write --OPTION=VALUE."

    var kind: Kind
    var json = false
    var noLaunch = false

    /// `words` follow `app`. Nil when they are for the engine host (`rick app start`), not an app CLI.
    static func parse(_ words: [String]) throws -> AppInvocation? {
        guard let first = words.first, !lifecycle.contains(first) else { return nil }
        if first == "list" { return AppInvocation(kind: .list, json: words.contains("--json")) }
        var call = AppInvocation(kind: .list), positional: [String] = [], options: [String: String] = [:], help = false
        var rest = words[...]
        while let word = rest.popFirst() {
            switch word {
            case "--json": call.json = true
            case "--no-launch": call.noLaunch = true
            case "--help", "-h": help = true
            case _ where word.hasPrefix("--") && word.count > 2:
                let pair = word.dropFirst(2).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                if pair.count == 2 { options[pair[0]] = pair[1] }
                else if positional.count == 2, let next = rest.first, !next.hasPrefix("--") { options[pair[0]] = next; rest.removeFirst() }
                else { options[pair[0]] = "true" }
            default: positional.append(word)
            }
        }
        guard let app = positional.first else { throw Args.Invalid(message: usage) }
        guard positional.count <= 2 else { throw Args.Invalid(message: "Unexpected \(positional[2]). Options start with --. " + usage) }
        let command = positional.dropFirst().first
        guard help || command == nil else { call.kind = .run(app: app, command: command!, options: options); return call }
        guard options.isEmpty else { throw Args.Invalid(message: "--help takes no options. " + usage) }
        call.kind = .help(app: app, command: command)
        return call
    }

    /// The arguments of the engine's `app` tool.
    var toolJSON: String {
        var object: [String: String]
        switch kind {
        case .list: object = ["action": "list"]
        case .help(let app, let command): object = ["action": "help", "app": app].merging(command.map { ["command": $0] } ?? [:]) { $1 }
        case .run(let app, let command, let options):
            let encoded = (try? JSONSerialization.data(withJSONObject: options, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            object = ["action": "run", "app": app, "command": command, "argsJSON": encoded]
        }
        return String(decoding: (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8), as: UTF8.self)
    }

    /// The tool says how a run went on its first line, so a failed command is a failed process.
    static func failed(_ result: String) -> Bool {
        guard let line = result.split(separator: "\n", maxSplits: 1).first else { return false }
        return line == "effect: failed" || line == "effect: refused"
    }
}
