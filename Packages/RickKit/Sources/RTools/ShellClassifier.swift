import Foundation
import RChat
import RHome
import RToolsCore

/// What a shell command can do, from the least to the most. A line is as risky as the worst command inside it.
enum ShellClass: Int, Comparable, Sendable {
    case readOnly, write, unknown, network, sensitive, execution, destructive, privilege

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    var risk: Risk {
        switch self {
        case .readOnly: .read
        case .write, .unknown, .sensitive, .privilege: .system
        case .network: .externalEffect
        case .execution, .destructive: .destructive
        }
    }

    var label: String {
        switch self {
        case .readOnly: "Only reads and prints."
        case .write: "Creates or changes files in this folder."
        case .unknown: "Runs a program Rick does not recognize, so assume it can do anything."
        case .network: "Uses the network, so it can download or send data."
        case .sensitive: "Touches credentials or Rick's own settings."
        case .execution: "Runs other code, so what it really does is not visible here."
        case .destructive: "Can delete or overwrite files for good."
        case .privilege: "Uses admin rights or changes system settings."
        }
    }
}

struct ShellVerdict: Sendable, Equatable {
    private(set) var worst = ShellClass.readOnly
    /// Targets worth a second look, as the user would write them.
    private(set) var flagged: [String] = []
    /// Items that `rm` and its kin would delete outside the workspace, counted as `BulkDelete` does.
    private(set) var deletes = 0
    /// A `find -delete` outside the workspace, whose matches are not known until it runs.
    private(set) var findDeletes = false
    /// A delete outside the workspace whose operands are only known when it runs: `xargs rm`, a `$variable` path, a relative path after a `cd` that could not be followed.
    private(set) var blindDeletes = false
    /// What `kill`, `killall`, `pkill` and an AppleScript `quit` aim at: process ids, bundle IDs and app names, for the caller to check for unsaved work.
    private(set) var quitTargets: [String] = []
    /// A write into a routine file or HEARTBEAT.md, which only the schedule tool may make.
    private(set) var routineWrite = false

    /// Why the line asks even on Auto, or nil.
    var alwaysAsk: String? { routineWrite ? "Edits a routine file, use the schedule tool" : findDeletes ? "Deletes files with find outside your workspace" : blindDeletes ? "Deletes files Rick cannot count before it runs, outside your workspace" : BulkDelete.reason(deletes) }

    var risk: Risk { worst.risk }

    /// The plain-language risk line shown on the approval card.
    var line: String {
        guard !flagged.isEmpty else { return worst.label }
        return worst.label + " Check: " + flagged.prefix(3).joined(separator: ", ") + (flagged.count > 3 ? " and \(flagged.count - 3) more" : "") + "."
    }

    mutating func add(_ kind: ShellClass, flagging target: String? = nil) {
        worst = max(worst, kind)
        if let target, flagged.last != target { flagged.append(target) }
    }

    mutating func merge(_ other: Self) {
        worst = max(worst, other.worst)
        flagged += other.flagged
        deletes += other.deletes
        findDeletes = findDeletes || other.findDeletes
        blindDeletes = blindDeletes || other.blindDeletes
        quitTargets += other.quitTargets
        routineWrite = routineWrite || other.routineWrite
    }

    mutating func delete(items: Int) { deletes += items }
    mutating func deleteWithFind() { findDeletes = true }
    mutating func deleteBlind() { blindDeletes = true }
    mutating func quit(_ targets: [String]) { quitTargets += targets }
    mutating func writeRoutineFile() { routineWrite = true }
}

/// Reads a shell line the way the shell would, enough to find every command in it: pipelines, `;`, `&&`, `||`, subshells, `$( )`, backticks and `<( )`.
/// Single quotes hide everything, so `echo "rm -rf"` holds one command. An unclosed quote clears `clean`. O(n) in the line, times the nesting depth of backticks.
struct ShellParser {
    struct Redirect { enum Kind { case read, write, append }; var kind: Kind; var target: String }
    struct Command { var words: [String] = []; var redirects: [Redirect] = [] }
    private enum Next { case argument, discard, redirect(Redirect.Kind) }

    private(set) var commands: [Command] = []
    private(set) var clean = true
    private let chars: [Character]
    private var i = 0
    private var command = Command()
    private var word: String?
    private var next = Next.argument

    init(_ line: String) {
        chars = Array(line)
        run(until: nil)
        flush()
    }

    private func peek(_ c: Character) -> Bool { i < chars.count && chars[i] == c }

    private mutating func append(_ text: String) { word = (word ?? "") + text }

    private mutating func endWord() {
        guard let finished = word else { return }
        word = nil
        switch next {
        case .argument: command.words.append(finished)
        case .redirect(let kind): command.redirects.append(Redirect(kind: kind, target: finished))
        case .discard: break
        }
        next = .argument
    }

    private mutating func flush() {
        endWord()
        if !command.words.isEmpty || !command.redirects.isEmpty { commands.append(command) }
        command = Command()
        next = .argument
    }

    private mutating func run(until closer: Character?) {
        while i < chars.count {
            let c = chars[i]; i += 1
            switch c {
            case "\\": if i < chars.count { if chars[i] != "\n" { append(String(chars[i])) }; i += 1 }
            case "'":
                var text = ""
                while i < chars.count, chars[i] != "'" { text.append(chars[i]); i += 1 }
                if i < chars.count { i += 1 } else { clean = false }
                append(text)
            case "\"": quoted()
            case "`": backtick()
            case "$": dollar()
            case "<", ">": redirect(c)
            case "&":
                if peek("&") { i += 1; flush() } else if peek(">") { endWord(); i += 1; if peek(">") { i += 1 }; next = .redirect(.write) } else { flush() }
            case "|": if peek("|") || peek("&") { i += 1 }; flush()
            case ";": flush()
            case "(": flush(); run(until: ")")
            case ")": flush(); if closer == ")" { return }
            case " ", "\t": endWord()
            case "#" where word == nil: while i < chars.count, !chars[i].isNewline { i += 1 }
            case _ where c.isNewline: flush()
            default: append(String(c))
            }
        }
    }

    private mutating func quoted() {
        append("")
        while i < chars.count {
            let c = chars[i]; i += 1
            switch c {
            case "\"": return
            case "\\": if i < chars.count { append(String(chars[i])); i += 1 }
            case "$": dollar()
            case "`": backtick()
            default: append(String(c))
            }
        }
        clean = false
    }

    private mutating func dollar() {
        guard peek("(") else { append("$"); return }
        i += 1
        if peek("(") { i += 1; arithmetic() } else { substitution() }
    }

    /// The commands inside run first, in the same list, and the outer word keeps a placeholder for their output.
    private mutating func substitution() {
        let outer = (command, word, next)
        (command, word, next) = (Command(), nil, Next.argument)
        run(until: ")")
        flush()
        (command, word, next) = outer
        append("$()")
    }

    /// `$(( ))` is numbers, except for a substitution inside it.
    private mutating func arithmetic() {
        var depth = 2
        while i < chars.count, depth > 0 {
            let c = chars[i]; i += 1
            if c == "(" { depth += 1 } else if c == ")" { depth -= 1 } else if c == "`" { backtick() } else if c == "$", peek("("), i + 1 < chars.count, chars[i + 1] != "(" { i += 1; substitution() }
        }
        if depth > 0 { clean = false }
        append("0")
    }

    private mutating func backtick() {
        let start = i
        while i < chars.count, chars[i] != "`" { i += chars[i] == "\\" ? 2 : 1 }
        guard i < chars.count else { clean = false; i = chars.count; return }
        let inner = ShellParser(String(chars[start..<i]).replacingOccurrences(of: "\\`", with: "`"))
        i += 1
        commands += inner.commands
        clean = clean && inner.clean
        append("`")
    }

    private mutating func redirect(_ c: Character) {
        if peek("(") { i += 1; substitution(); return }
        if let fd = word, !fd.isEmpty, fd.allSatisfy(\.isNumber) { word = nil } else { endWord() }
        let doubled = peek(c)
        if doubled { i += 1 }
        if c == "<", doubled { if peek("<") || peek("-") { i += 1 }; next = .discard; return }
        if peek("&") { i += 1; while i < chars.count, chars[i].isNumber || chars[i] == "-" { i += 1 }; return }
        if peek("|") { i += 1 }
        next = .redirect(c == "<" ? .read : doubled ? .append : .write)
    }
}

/// Sorts a shell line into the classes above, so the approval card can say what it does and the risk follows the worst part.
/// Anything not recognized counts as `unknown`, never as safe. O(n) in the line, plus one file lookup per path it names.
struct ShellClassifier: Sendable {
    let paths: FilePaths
    let directory: URL
    /// Set once a `cd` goes somewhere only known when it runs, so a relative path after it cannot be placed.
    var lost = false

    /// Each command is read in the folder the `cd` before it left, and only the first folder is known to be Rick's own.
    func classify(_ line: String) -> ShellVerdict {
        let parsed = ShellParser(line)
        var verdict = ShellVerdict(), scope = self
        if !parsed.clean { verdict.add(.unknown) }
        for command in parsed.commands {
            verdict.merge(scope.classify(command))
            scope = scope.moved(by: command)
        }
        return verdict
    }

    private func moved(by command: ShellParser.Command) -> Self {
        guard let first = command.words.first, ["cd", "pushd"].contains(Self.program(first)) else { return self }
        guard let target = command.words.dropFirst().first(where: { !$0.hasPrefix("-") }) else { return Self(paths: paths, directory: paths.home, lost: lost) }
        guard let url = resolve(target) else { return Self(paths: paths, directory: directory, lost: true) }
        return Self(paths: paths, directory: url, lost: lost)
    }

    private func classify(_ command: ShellParser.Command) -> ShellVerdict {
        var verdict = ShellVerdict()
        var words = command.words[...], feeds = false
        while let first = words.first {
            let name = Self.program(first)
            feeds = feeds || name == "xargs"
            if Self.keywords.contains(name) || Self.isAssignment(first) {
                words = words.dropFirst()
            } else if Self.blocks.contains(name) {
                words = []
            } else if Self.wrappers.contains(name) {
                words = words.dropFirst()
                while let option = words.first, option.hasPrefix("-") || Self.isAssignment(option) || Self.isDuration(option) { words = words.dropFirst() }
            } else {
                break
            }
        }
        if let first = words.first {
            let args = words.dropFirst()
            let scripts = run(Self.program(first), args, into: &verdict)
            countDeletes(Self.program(first), args, fedByPipe: feeds, into: &verdict)
            collectQuits(Self.program(first), args, into: &verdict)
            let changes = verdict.worst == .write || verdict.worst == .destructive
            var unread = scripts
            for arg in args where !arg.hasPrefix("-") {
                if let script = unread.firstIndex(of: arg) { unread.remove(at: script) } else {
                    touch(arg, writes: changes, into: &verdict)
                    if changes, inRoutineFiles(arg) { verdict.writeRoutineFile() }
                }
            }
            for target in Self.sedTargets(in: scripts) where !Self.devices.contains(target) { touch(target, writes: changes, into: &verdict) }
        }
        for redirect in command.redirects where !Self.devices.contains(redirect.target) {
            let writes = redirect.kind != .read
            if writes { verdict.add(redirect.kind == .write && overwrites(redirect.target) ? .destructive : .write) }
            touch(redirect.target, writes: writes, into: &verdict)
            if writes, inRoutineFiles(redirect.target) { verdict.writeRoutineFile() }
        }
        return verdict
    }

    /// Whether a word names a file the schedule tool owns. A path decided at run time is not seen, like everywhere in this classifier. O(1) per word.
    private func inRoutineFiles(_ word: String) -> Bool {
        guard let url = resolve(word) else { return false }
        return [RickHome.resolved(), RickHome(root: paths.home.appending(path: ".rick"))].contains { paths.inside(url, $0.routines, ignoringCase: true) || paths.inside(url, $0.heartbeat, ignoringCase: true) }
    }

    private static let removers: Set<String> = ["rm", "trash", "unlink", "rmdir", "srm"]

    /// What a delete reaches outside the workspace: each operand, with patterns expanded, counted. A path decided at run time is not counted. O(operands x cap).
    private func countDeletes(_ name: String, _ args: ArraySlice<String>, fedByPipe: Bool, into v: inout ShellVerdict) {
        let operands = args.filter { !$0.hasPrefix("-") }
        if Self.removers.contains(name) {
            if fedByPipe { v.deleteBlind() }
            for operand in operands {
                guard let base = resolve(operand), !lost || operand.hasPrefix("/") || operand.hasPrefix("~") else { v.deleteBlind(); continue }
                let last = (operand as NSString).lastPathComponent
                let matches = last.contains(where: { "*?[{".contains($0) }) ? BulkDelete.expand(base.path + "/" + last) : [base]
                for url in matches where !paths.inWorkspace(url) { v.delete(items: BulkDelete.items(at: url)) }
            }
        } else if name == "find", args.contains("-delete") || (args.contains("-exec") && args.contains("rm")) {
            let roots = args.prefix { !$0.hasPrefix("-") && $0 != "(" && $0 != "!" }
            if (roots.isEmpty ? [directory] : roots.compactMap(resolve)).contains(where: { !paths.inWorkspace($0) }) { v.deleteWithFind() }
        }
    }

    private static let scriptChanges: Set<String> = ["set", "delete", "make", "move", "duplicate", "send", "reply", "forward", "quit", "close", "save", "run", "do", "load", "keystroke", "key", "click", "open", "empty", "restart", "shut", "log", "sleep", "write", "copy", "paste", "launch", "print", "eject", "mount", "perform", "select", "add", "remove", "insert", "create", "new", "import", "export"]

    /// An inline AppleScript made only of `-e` lines with no word that changes, sends, runs or quits anything. Strings and comments are not read as words. O(length).
    private static func readsOnly(osascript args: ArraySlice<String>) -> Bool {
        var scripts: [String] = [], rest = args
        while let arg = rest.popFirst() {
            guard arg == "-e", let script = rest.popFirst() else { return false }
            scripts.append(script)
        }
        return !scripts.isEmpty && scripts.allSatisfy { script in
            AppleScriptLexer.tokens(script)?.allSatisfy { token in if case .word(let word) = token { !scriptChanges.contains(word) } else { true } } ?? false
        }
    }

    private static let quitScript = NSRegularExpression.constant(#"\bquit\b"#, options: [.caseInsensitive])
    private static let scriptedApp = NSRegularExpression.constant(#"\b(?:application|app)\s+(?:id\s+)?"([^"]+)""#, options: [.caseInsensitive])

    /// What a command that ends processes, or an osascript `quit`, aims at. O(args).
    private func collectQuits(_ name: String, _ args: ArraySlice<String>, into v: inout ShellVerdict) {
        switch name {
        case "kill", "killall", "pkill":
            var rest = args
            while let arg = rest.popFirst() {
                if arg.hasPrefix("-") { if ["-s", "-u", "-g", "-t", "-P", "-signal"].contains(arg) { _ = rest.popFirst() } } else { v.quit([arg]) }
            }
        case "osascript":
            for script in args where Self.quitScript.hasMatch(in: script) {
                v.quit(Self.scriptedApp.matches(in: script, range: NSRange(script.startIndex..., in: script)).compactMap { Range($0.range(at: 1), in: script).map { String(script[$0]) } })
            }
        default: break
        }
    }

    /// Returns the arguments that are program text rather than paths, so they are not read as files.
    private func run(_ name: String, _ args: ArraySlice<String>, into v: inout ShellVerdict) -> [String] {
        func has(_ flags: String...) -> Bool { args.contains { flags.contains($0) } }
        func short(_ flag: Character) -> Bool { args.contains { $0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains(flag) } }
        func long(_ prefix: String) -> Bool { args.contains { $0.hasPrefix(prefix) } }
        guard !name.contains("/") else { v.add(.execution); return [] }
        var scripts: [String] = []
        switch name {
        case "find":
            v.add(.readOnly)
            v.merge(execs(in: args))
            if has("-delete") { v.add(.destructive) }
            if long("-fprint") || has("-fls") { v.add(.write) }
        case "fd", "fdfind", "rg":
            v.add(has("-x", "-X", "--exec", "--exec-batch", "--pre") ? .execution : .readOnly)
        case "git": git(args, into: &v)
        case "sed": let scan = Self.sed(args); scripts = scan.scripts; v.add(scan.worst)
        case "base64": v.add(short("o") || long("--output") ? .write : .readOnly)
        case "uniq": v.add(args.filter { !$0.hasPrefix("-") }.count >= 2 ? .write : .readOnly)
        case "sort": v.add(short("o") || long("--output") ? .write : .readOnly)
        case "awk", "gawk", "nawk", "mawk":
            let risky = ["system", "getline", "|", ">"]
            v.add(has("-f") || args.contains(where: { arg in risky.contains { arg.contains($0) } }) ? .execution : .readOnly)
        case "defaults": v.add(args.first.map { Self.defaultsReads.contains($0) } == true ? .readOnly : .privilege)
        case "osascript": v.add(args.contains(where: { $0.contains("administrator privileges") }) ? .privilege : Self.readsOnly(osascript: args) ? .readOnly : .execution)
        case "mv", "cp": v.add(overwrites(args.filter { !$0.hasPrefix("-") }) ? .destructive : .write)
        case "chmod", "chown", "chgrp": v.add(.destructive)
        case "rsync":
            v.add(.write)
            if long("--delete") || has("--remove-source-files") { v.add(.destructive) }
            if args.contains(where: { !$0.hasPrefix("-") && !$0.hasPrefix("/") && $0.contains(":") }) { v.add(.network) }
        default:
            v.add(Self.kinds[name] ?? Self.kinds[name.trimmingCharacters(in: Self.versionSuffix)] ?? .unknown)
            if Self.downloads.contains(name) { v.add(.network) }
        }
        return scripts
    }

    /// What a find's `-exec` commands do, each read as a command of its own. One that never ends in `;` or `+` cannot be read.
    private func execs(in args: ArraySlice<String>) -> ShellVerdict {
        var verdict = ShellVerdict()
        var rest = args
        while let arg = rest.popFirst() {
            guard ["-exec", "-execdir", "-ok", "-okdir"].contains(arg) else { continue }
            let body = rest.prefix { $0 != ";" && $0 != "+" }
            rest = rest.dropFirst(body.count)
            if rest.popFirst() == nil || body.isEmpty { verdict.add(.execution) } else { verdict.merge(classify(ShellParser.Command(words: Array(body)))) }
        }
        return verdict
    }

    private func git(_ args: ArraySlice<String>, into v: inout ShellVerdict) {
        var rest = args
        while let option = rest.first, option.hasPrefix("-") {
            if option == "-c" { v.add(.execution) }
            rest = rest.dropFirst(option == "-C" || option == "-c" ? 2 : 1)
        }
        guard let sub = rest.first else { v.add(.readOnly); return }
        let words = Set(rest.dropFirst())
        let operands = words.filter { !$0.hasPrefix("-") }
        let flags = words.subtracting(operands)
        func has(_ flags: String...) -> Bool { flags.contains { words.contains($0) } }
        func short(_ flag: Character) -> Bool { words.contains { $0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains(flag) } }
        switch sub {
        case "reset": v.add(has("--hard", "--merge", "--keep") ? .destructive : .write)
        case "clean": v.add(has("--dry-run") || short("n") ? .readOnly : .destructive)
        case "checkout":
            let branching = short("b") || short("B") || has("--orphan", "--detach")
            let discards = has("--", "-f", "--force", "-p", "--patch") || (!branching && (operands.count >= 2 || operands.contains { resolve($0).map { FileManager.default.fileExists(atPath: $0.path) } ?? true }))
            v.add(discards ? .destructive : .write)
        case "restore": v.add(!flags.isEmpty && flags.isSubset(of: ["--staged", "-S"]) ? .write : .destructive)
        case "switch": v.add(has("-f", "--force", "--discard-changes") ? .destructive : .write)
        case "push":
            v.add(.network)
            if has("--force", "-f", "--force-with-lease", "--delete", "-d", "--mirror", "--prune") || operands.contains(where: { $0.hasPrefix("+") || $0.hasPrefix(":") }) { v.add(.destructive) }
        case "clone", "fetch", "ls-remote": v.add(.network)
        case "pull", "submodule": v.add(.network); v.add(.write)
        case "branch":
            if has("-D", "-d", "--delete") { v.add(.destructive) } else { v.add(has("-m", "-M", "-c", "-C") || !operands.isEmpty ? .write : .readOnly) }
        case "tag":
            if has("-d", "--delete") { v.add(.destructive) } else { v.add(has("-a", "-s", "-m") || !operands.isEmpty ? .write : .readOnly) }
        case "stash":
            let action = rest.dropFirst().first ?? ""
            if ["drop", "clear"].contains(action) { v.add(.destructive) } else { v.add(["list", "show"].contains(action) ? .readOnly : .write) }
        case "config": v.add(has("--get", "--get-all", "--list", "-l") ? .readOnly : .write)
        case "remote":
            if operands.isEmpty || has("show", "get-url") { v.add(.readOnly) } else { v.add(has("update") ? .network : .write) }
        case "reflog": v.add(has("expire", "delete") ? .destructive : .readOnly)
        case "worktree":
            if has("remove", "prune") { v.add(.destructive) } else { v.add(has("list") ? .readOnly : .write) }
        case "rm", "gc", "prune", "filter-branch", "filter-repo": v.add(.destructive)
        case _ where Self.gitReads.contains(sub): v.add(args.contains(where: { $0.hasPrefix("--output") }) ? .write : .readOnly)
        case _ where Self.gitWrites.contains(sub): v.add(.write)
        default: v.add(.unknown)
        }
    }

    /// The worst a sed command line does: `-i` and a `w` command or flag write, `e` and `-f` run code. The script is the `-e` text, else the first plain word; reading every word would take a file called `error.log` for a command.
    private static func sed(_ args: ArraySlice<String>) -> (worst: ShellClass, scripts: [String]) {
        var scripts: [String] = [], words: [String] = [], worst = ShellClass.readOnly
        var rest = args
        while let arg = rest.popFirst() {
            if arg == "--" { words += rest; break }
            if arg.hasPrefix("--") {
                let name = arg.prefix { $0 != "=" }, inline = arg.contains("=") ? String(arg.drop { $0 != "=" }.dropFirst()) : nil
                switch name {
                case "--in-place": worst = max(worst, .write)
                case "--expression": if let script = inline ?? rest.popFirst() { scripts.append(script) }
                case "--file": worst = .execution; if inline == nil { _ = rest.popFirst() }
                case "--line-length": if inline == nil { _ = rest.popFirst() }
                default: break
                }
            } else if arg.hasPrefix("-"), arg.count > 1 {
                var flags = arg.dropFirst()
                while let flag = flags.popFirst() {
                    switch flag {
                    case "i": worst = max(worst, .write); flags = ""; if rest.first == "" { _ = rest.popFirst() }
                    case "e": scripts.append(flags.isEmpty ? (rest.popFirst() ?? "") : String(flags)); flags = ""
                    case "f": worst = .execution; if flags.isEmpty { _ = rest.popFirst() }; flags = ""
                    case "l": if flags.isEmpty { _ = rest.popFirst() }; flags = ""
                    default: break
                    }
                }
            } else {
                words.append(arg)
            }
        }
        if scripts.isEmpty, let script = words.first { scripts = [script] }
        for script in scripts where sedExecutesPattern.hasMatch(in: script) { return (.execution, scripts) }
        if !sedTargets(in: scripts).isEmpty { worst = max(worst, .write) }
        return (worst, scripts)
    }

    /// The files a script's `w` commands and `s///w` flags name, each running to the end of its line.
    private static func sedTargets(in scripts: [String]) -> [String] {
        scripts.flatMap { script in
            sedWritesPattern.matches(in: script, range: NSRange(script.startIndex..., in: script)).compactMap { match in
                Range(match.range(at: 2), in: script).map { String(script[$0]) }
            }
        }
    }

    /// A sed command sits at the start of the script or after `;`, `{`, `}` or a newline, behind an optional address.
    private static let sedCommand = #"(?:^|[;{}\n])\s*(?:(?:\d+|\$|/(?:\\.|[^/])*/)(?:\s*,\s*(?:\d+|\$|/(?:\\.|[^/])*/))?\s*!?\s*)?"#
    /// `e`, or an `s` command with the `e` flag.
    private static let sedExecutes = sedCommand + #"(?:e|s(.)(?:\\.|(?!\1).)*\1(?:\\.|(?!\1).)*\1[0-9gpiImM]*e)"#
    /// `w` and `W`, or an `s` command with the `w` flag, then the file name.
    private static let sedWrites = sedCommand + #"(?:[wW]|s(.)(?:\\.|(?!\1).)*\1(?:\\.|(?!\1).)*\1[0-9gpiImMe]*w)\s*([^\n]*)"#

    private static let sedExecutesPattern = NSRegularExpression.constant(sedExecutes)
    private static let sedWritesPattern = NSRegularExpression.constant(sedWrites)

    /// A file the shell would replace. Anything it cannot resolve until it runs counts as replacing.
    private func overwrites(_ operands: [String]) -> Bool {
        guard operands.count >= 2, let destination = resolve(operands[operands.count - 1]) else { return true }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: destination.path, isDirectory: &isFolder) else { return false }
        guard isFolder.boolValue else { return true }
        return operands.dropLast().contains { source in
            source.contains { "*?[".contains($0) } || FileManager.default.fileExists(atPath: destination.appending(path: (source as NSString).lastPathComponent).path)
        }
    }

    private func overwrites(_ target: String) -> Bool {
        resolve(target).map { FileManager.default.fileExists(atPath: $0.path) } ?? true
    }

    /// Flags a path that holds secrets, and for a command that changes things, one outside the working folder or in a protected place.
    private func touch(_ argument: String, writes: Bool, into v: inout ShellVerdict) {
        var word = argument
        if let eq = word.firstIndex(of: "="), eq != word.startIndex, word[..<eq].allSatisfy(\.isLetter) { word = String(word[word.index(after: eq)...]) }
        guard word.hasPrefix("/") || word.hasPrefix("~") || word.hasPrefix("$") || word.contains("..") else { return }
        guard let url = resolve(word) else { if writes { v.add(.destructive, flagging: word + " (decided when it runs)") }; return }
        if paths.isSecret(url) || paths.isProtected(url) { v.add(.sensitive, flagging: display(url)) }
        else if writes, strays(url) { v.add(.destructive, flagging: display(url)) }
        else if writes, !paths.inside(url, directory, ignoringCase: true) { v.add(.write, flagging: display(url)) }
    }

    /// Nil when the shell decides the path only at run time.
    private func resolve(_ word: String) -> URL? {
        var path = word
        for home in ["~", "$HOME", "${HOME}"] where path == home || path.hasPrefix(home + "/") { path = paths.home.path + path.dropFirst(home.count); break }
        guard !path.contains("$"), !path.hasPrefix("~") else { return nil }
        var url = URL(fileURLWithPath: path.hasPrefix("/") ? path : directory.path + "/" + path).standardizedFileURL
        if url.lastPathComponent.contains(where: { "*?[".contains($0) }) { url.deleteLastPathComponent() }
        return url
    }

    /// Where a new file does harm: the home folder itself, its hidden folders and Library (shell startup files, launch agents), and anywhere outside home that is not /tmp or a volume.
    /// The user's own folders, such as Desktop, Documents and Downloads, are fine to add to.
    private func strays(_ url: URL) -> Bool {
        let home = FilePaths.canonical(paths.home).path.lowercased(), path = FilePaths.canonical(url).path.lowercased()
        guard path.hasPrefix(home + "/") else { return path == home || !paths.extraWritable.contains { paths.inside(url, $0) } }
        let first = path.dropFirst(home.count + 1).prefix { $0 != "/" }
        guard first.hasPrefix(".") || first == "library" else { return false }
        return !paths.inside(directory, paths.home.appending(path: String(first)), ignoringCase: true)
    }

    private func display(_ url: URL) -> String {
        let home = paths.home.path
        return url.path.hasPrefix(home + "/") ? "~" + url.path.dropFirst(home.count) : url.path
    }

    /// The program a word runs. A path counts as its file name only inside a system folder, since anywhere else the file can be anything.
    /// Lowercased, because the file system is not case sensitive, so `RM` runs `rm`.
    private static func program(_ word: String) -> String {
        guard word.contains("/") else { return word.lowercased() }
        let path = word as NSString
        return binFolders.contains(path.deletingLastPathComponent) ? path.lastPathComponent.lowercased() : word
    }

    private static func isAssignment(_ word: String) -> Bool {
        guard let eq = word.firstIndex(of: "="), eq != word.startIndex, !word[word.startIndex].isNumber else { return false }
        return word[..<eq].allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    private static func isDuration(_ word: String) -> Bool { word.first?.isNumber == true && word.allSatisfy { $0.isNumber || "smhd.".contains($0) } }

    private static let binFolders: Set<String> = ["/bin", "/sbin", "/usr/bin", "/usr/sbin", "/usr/local/bin", "/opt/homebrew/bin"]
    private static let devices: Set<String> = ["/dev/null", "/dev/stdout", "/dev/stderr", "/dev/tty"]
    private static let versionSuffix = CharacterSet(charactersIn: "0123456789.")
    private static let defaultsReads: Set<String> = ["read", "read-type", "domains", "find", "export"]
    /// Shell grammar words: dropped from the front of a command, or, for the ones that introduce a list rather than a command, the whole command.
    private static let keywords: Set<String> = ["!", "{", "if", "then", "else", "elif", "while", "until", "do", "coproc"]
    private static let blocks: Set<String> = ["for", "select", "case", "esac", "fi", "done", "}", "function"]
    /// Programs that run what follows them.
    private static let wrappers: Set<String> = ["env", "command", "builtin", "exec", "nohup", "time", "nice", "caffeinate", "timeout", "gtimeout", "stdbuf", "xargs", "setsid"]
    private static let downloads: Set<String> = ["brew", "npm", "npx", "pnpm", "yarn", "pip", "pip3", "pipx", "cargo", "gem", "go", "bun", "deno", "swift", "xcodebuild"]
    private static let gitReads: Set<String> = ["status", "log", "diff", "show", "blame", "grep", "rev-parse", "rev-list", "ls-files", "ls-tree", "describe", "shortlog", "cat-file", "name-rev", "whatchanged", "count-objects", "fsck", "help", "version", "merge-base", "show-ref", "for-each-ref", "check-ignore", "diff-tree", "diff-files", "diff-index"]
    private static let gitWrites: Set<String> = ["add", "commit", "merge", "rebase", "cherry-pick", "revert", "init", "mv", "apply", "am", "notes", "bisect"]

    private static let kinds: [String: ShellClass] = {
        let groups: [(ShellClass, String)] = [
            (.readOnly, "ls cat head tail wc grep egrep fgrep ag file stat du df pwd echo printf true false : test [ [[ which whereis type whoami id date uname hostname cut tr diff cmp basename dirname realpath readlink jq seq sleep tree uptime ps lsof sw_vers mdfind mdls shasum md5 cksum od hexdump strings column nl rev paste comm join fold expand cd pushd popd export unset read whatis locale getconf pbpaste tput clear jobs wait cal bc expr groups ioreg system_profiler"),
            (.write, "mkdir touch ln tee install tar zip unzip gzip gunzip bzip2 ditto mktemp trash patch pbcopy screencapture"),
            (.destructive, "rm rmdir unlink shred srm dd truncate diskutil mkfs newfs fdisk hdiutil kill killall pkill"),
            (.network, "curl wget ssh scp sftp nc ncat netcat telnet ftp ping traceroute nslookup dig host whois mosh ssh-keyscan"),
            (.privilege, "sudo su doas launchctl systemsetup spctl csrutil security tccutil dscl sysadminctl scutil networksetup pmset nvram dseditgroup visudo passwd crontab at chflags pfctl"),
            (.execution, "python python3 python2 node ruby perl php lua sh bash zsh dash ksh fish csh tcsh eval source . make cmake swift swiftc java javac gcc clang cc c++ g++ rustc tclsh Rscript julia expect watch script xcodebuild bun deno brew npm npx pnpm yarn pip pip3 pipx cargo gem go")
        ]
        return Dictionary(groups.flatMap { kind, names in names.split(separator: " ").map { (String($0), kind) } }, uniquingKeysWith: { first, _ in first })
    }()
}
