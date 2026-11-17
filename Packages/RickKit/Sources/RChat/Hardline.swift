import Foundation
import RHome

/// Commands no approval can unlock. They are checked before any policy or prompt.
/// This is a backstop for the worst cases, not a sandbox: a pattern list cannot see through other programs or encodings. What protects the user is the approval card
/// and `ShellClassifier`.
public enum Hardline {
    private static let tools: Set<String> = ["shell", "computer", "mcp", "automation"]
    /// The top-level folders of a home folder that Rick never deletes or moves whole.
    public static let userFolders = ["Desktop", "Documents", "Downloads", "Pictures", "Movies", "Music", "Library"]
    private static let folderNames = userFolders.joined(separator: "|")
    /// The home folder, a top-level folder of it, or a system folder, as a shell word. `rm -rf ~/Downloads/old` is not one: only the folder itself or everything in it.
    private static let roots = #"(?:~|\$HOME|\$\{HOME\}|/Users/[^/\s'"]+)(?:/(?:\#(folderNames)))?|/(?:System|Library|usr|bin|sbin|etc|var|private|Applications|Users|opt)"#
    private static let target = #"(?<=\s)["']?(?:\#(roots))/?\*?["']?(?=\s|$|[;&|)`])"#
    private static let removers = #"\b(?:rm|srm|trash|unlink|shred|rmdir)\s+[^\n;&|]*?"#
    private static let hfsRoots = #""[^":]*:Users:[^":]+(?::(?:\#(folderNames)))?:?""#
    private static let patterns: [(reason: String, regex: NSRegularExpression)] = [
        ("deleting the whole disk or home folder", #"\brm\s+(?:-[a-zA-Z]*\s+)*(?:/|~|\$HOME|/\*|~/\*)(?:\s|$)"#),
        ("running as root", #"(?:^|[\s;&|(\\"'`])sudo\b"#),
        ("erasing or formatting a disk", #"\b(?:mkfs(?:\.\w+)?|newfs\w*|diskutil\s+(?:erase|partition|zero|secure))"#),
        ("writing to a raw disk", #"\bdd\b[^\n]*\bof=/dev/(?:r?disk|sd)"#),
        ("a fork bomb", #":\(\)\s*\{\s*:\s*\|\s*:"#),
        ("piping a download into a shell", #"\b(?:curl|wget)\b[^\n|]*\|\s*(?:sudo\s+)?(?:ba|z|da)?sh\b"#),
        ("changing system integrity protection", #"\bcsrutil\b"#),
        ("reading keychain secrets", #"\bsecurity\s+(?:dump-keychain|find-(?:generic|internet)-password\b[^\n]*\s-[a-z]*[wg])"#),
        ("recursively opening up permissions on the root", #"\bch(?:mod|own)\s+-R\s+[^\n]*\s/(?:\s|$)"#),
        ("deleting your home folder, a top-level folder of it or a system folder", removers + target),
        ("deleting everything under your home folder or a system folder with find", #"\bfind\s+(?:-[HLPDfxsO]\S*\s+)*["']?(?:\#(roots))/?["']?(?=\s)(?![^\n;&|]*\s-(?:i?name|i?path|i?regex|i?lname|[acm](?:time|min)|size|newer|empty|perm|user)\b)[^\n;&|]*\s-delete\b"#),
        ("deleting a top-level folder of your home folder from a script", #"\bdelete\s+\(?\s*(?:(?:every\s+(?:item|file|folder)|folder\s+"(?:\#(folderNames))")\s+of\s+)\(?\s*(?:home\b|path to home folder\b|startup disk\b)"#),
        ("moving files into /dev/null", #"\bmv\s+[^\n;&|]*\s/dev/null\b"#),
        ("deleting your home folder or a top-level folder of it from a script", #"\b(?:delete|move)\s+\(?\s*(?:(?:folder|alias|item|file|disk)\s+)?\(?(?:POSIX file\s+)?(?:path to (?:home|\#(folderNames.lowercased())) folder\b|"(?:\#(roots))/?"|\#(hfsRoots))"#)
    ].map { ($0.0, NSRegularExpression.constant($0.1, options: [.caseInsensitive])) }

    /// Why this request is out of bounds, or nil. Only tools that run arbitrary commands are scanned.
    public static func violation(tool: String, text: String) -> String? {
        guard tools.contains(tool) else { return nil }
        return patterns.first { $0.regex.hasMatch(in: text) }?.reason ?? ShellScan.violation(text)
    }
}

/// Reads shell text the way the shell would for the commands that remove or move a protected folder, so `"$HOME"/Documents`, `~//Documents`, `~/Documents/.`, a glob in a folder reached with `cd`, a pipe into `xargs rm`,
/// `find -exec rm`, `rsync --delete`, `mv` and an interpreter's delete call are all seen as what they reach. A path decided at run time is not resolved; `ShellClassifier` makes those ask. O(n) in the text, one nesting level of script strings.
private enum ShellScan {
    struct Segment { var words: [String] = []; var piped = false }

    private static let removers: Set<String> = ["rm", "srm", "trash", "unlink", "shred", "rmdir"]
    private static let wrappers: Set<String> = ["env", "command", "builtin", "exec", "nohup", "time", "nice", "caffeinate", "timeout", "gtimeout", "stdbuf", "setsid"]
    private static let xargsValued: Set<String> = ["-I", "-n", "-P", "-L", "-s", "-d", "-E", "-a"]
    private static let listers: Set<String> = ["ls", "find", "fd", "echo", "printf"]
    private static let interpreters: Set<String> = ["python", "python2", "python3", "ruby", "node", "perl", "php", "osascript"]
    private static let homeHints = ["homedir", "home", "expanduser", "userprofile"]
    private static let assignment = NSRegularExpression.constant(#"^([A-Za-z_]\w*)=(.*)$"#)
    private static let reference = NSRegularExpression.constant(#"\$(?:\{(\w+)\}|(\w+))"#)
    private static let deleteCalls = ["rmtree", "rm_rf", "rm_r", "rmsync", "rmdirsync", "unlinksync", "removedirs", "send2trash", "fileutils.rm", "os.remove", "os.rmdir", "os.unlink", "shutil.move", "trashitem", "removeitem"]
    private static let findFilters: Set<String> = ["-name", "-iname", "-path", "-ipath", "-regex", "-iregex", "-lname", "-ilname", "-atime", "-ctime", "-mtime", "-amin", "-cmin", "-mmin", "-size", "-newer", "-empty", "-perm", "-user"]
    private static let systemFolders: Set<String> = ["system", "library", "usr", "bin", "sbin", "etc", "var", "private", "applications", "users", "opt"]
    private static let literal = NSRegularExpression.constant(#""(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'"#)
    private static let home = ["Users", "~"]

    static func violation(_ text: String, depth: Int = 0) -> String? {
        var cwd: [String]?, vars: [String: String] = [:]
        var before: (name: String, args: [String])?
        for segment in segments(text) {
            var words = segment.words[...], stdin = false
            while let word = words.first, let match = assignment.firstMatch(in: word, range: NSRange(word.startIndex..., in: word)), let key = Range(match.range(at: 1), in: word), let value = Range(match.range(at: 2), in: word) {
                vars[String(word[key])] = expand(String(word[value]), vars)
                words = words.dropFirst()
            }
            while let first = words.first {
                let name = base(first)
                if wrappers.contains(name) {
                    words = words.dropFirst()
                    while let option = words.first, option.hasPrefix("-") || option.contains("=") || option.first?.isNumber == true { words = words.dropFirst() }
                } else if name == "xargs" {
                    stdin = true
                    words = words.dropFirst()
                    while let option = words.first, option.hasPrefix("-") { words = words.dropFirst(xargsValued.contains(option) ? 2 : 1) }
                } else { break }
            }
            guard let first = words.first else { continue }
            let name = base(first), args = Array(words.dropFirst()), operands = args.filter { !$0.hasPrefix("-") }
            defer { before = (name, operands) }
            func reaches(_ word: String) -> Bool { path(expand(word, vars), in: cwd).map(isRoot) == true }
            if redirects(segment.words).contains(where: reaches) { return "overwriting your home folder, a top-level folder of it or a system folder" }
            switch name {
            case "cd", "pushd": cwd = operands.first.map { path($0, in: cwd) } ?? home
            case _ where removers.contains(name):
                if operands.contains(where: reaches) { return "deleting your home folder, a top-level folder of it or a system folder" }
                if stdin, segment.piped, operands.isEmpty, let before, listers.contains(before.name), (before.args.isEmpty ? cwd.map(isRoot) == true : before.args.contains(where: reaches)), !(before.name == "find" && before.args.contains(where: findFilters.contains)) {
                    return "deleting everything listed under your home folder, a top-level folder of it or a system folder"
                }
            case "find":
                let roots = args.prefix { !$0.hasPrefix("-") && $0 != "(" && $0 != "!" }
                let deletes = args.contains("-delete") || zip(args, args.dropFirst()).contains { ["-exec", "-execdir", "-ok", "-okdir"].contains($0) && base($1) == "rm" }
                let named = zip(args, args.dropFirst()).contains { ["-name", "-iname", "-path", "-ipath"].contains($0) && protectedName(($1 as NSString).lastPathComponent) }
                func atHome(_ word: String) -> Bool { path(expand(word, vars), in: cwd).map { $0.count <= 2 } == true }
                if deletes, !args.contains(where: findFilters.contains), roots.isEmpty ? cwd.map(isRoot) == true : roots.contains(where: reaches) { return "deleting everything under your home folder or a system folder with find" }
                if deletes, named, roots.isEmpty ? cwd.map({ $0.count <= 2 }) == true : roots.contains(where: atHome) { return "deleting a top-level folder of your home folder by name with find" }
            case "rsync":
                if args.contains(where: { $0.hasPrefix("--delete") || $0 == "--del" }), let destination = operands.last, operands.count >= 2, reaches(destination) { return "syncing with delete into your home folder, a top-level folder of it or a system folder" }
                if args.contains("--remove-source-files"), operands.dropLast().contains(where: reaches) { return "moving your home folder, a top-level folder of it or a system folder out with rsync" }
            case "cp", "truncate":
                if name == "truncate" || operands.first == "/dev/null", operands.contains(where: reaches) { return "emptying your home folder, a top-level folder of it or a system folder" }
            case "ln":
                if args.contains(where: { $0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains("f") }) || args.contains("--force"), let target = operands.last, reaches(target) { return "replacing your home folder, a top-level folder of it or a system folder with a link" }
            case "chflags":
                if args.contains(where: { $0.hasPrefix("-") && $0.contains("R") }), operands.contains(where: reaches) { return "changing flags across your home folder, a top-level folder of it or a system folder" }
            case "tar":
                if args.contains("--remove-files"), operands.contains(where: reaches) { return "archiving and removing your home folder, a top-level folder of it or a system folder" }
            case "git":
                if operands.contains("clean"), args.contains(where: { $0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains("f") || $0 == "--force" }), operands.contains(where: reaches) || cwd.map(isRoot) == true { return "cleaning your home folder, a top-level folder of it or a system folder" }
            case "mv":
                if operands.dropLast().contains(where: reaches) { return "moving your home folder, a top-level folder of it or a system folder" }
            case _ where interpreters.contains(name) && depth == 0:
                for word in args {
                    let calls = deleteCalls.contains(where: word.lowercased().contains)
                    for match in literal.matches(in: word, range: NSRange(word.startIndex..., in: word)) {
                        guard let range = Range(match.range, in: word) else { continue }
                        let text = String(word[range].dropFirst().dropLast())
                        if let reason = violation(text, depth: 1) { return reason }
                        if calls, reaches(text) || homeHints.contains(where: word.lowercased().contains) && reaches((text.hasPrefix("/") ? "~" : "~/") + text) { return "deleting your home folder, a top-level folder of it or a system folder from a script" }
                    }
                }
            default: break
            }
        }
        return nil
    }

    private static func base(_ word: String) -> String { (word as NSString).lastPathComponent.lowercased() }

    /// `$NAME` and `${NAME}` the line already assigned a value; others stay, so the path is unknown.
    private static func expand(_ word: String, _ vars: [String: String]) -> String {
        guard !vars.isEmpty, word.contains("$") else { return word }
        var result = word
        for match in reference.matches(in: word, range: NSRange(word.startIndex..., in: word)).reversed() {
            guard let whole = Range(match.range, in: word), let key = Range(match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2), in: word), let value = vars[String(word[key])] else { continue }
            result.replaceSubrange(whole, with: value)
        }
        return result
    }

    /// The files a segment's `>`, `>>` and `>|` write to. A glob or name may be glued to the operator.
    private static func redirects(_ words: [String]) -> [String] {
        words.enumerated().compactMap { index, word in
            guard let at = word.firstIndex(of: ">"), word[..<at].allSatisfy(\.isNumber) else { return nil }
            let rest = word[word.index(after: at)...].drop { $0 == ">" || $0 == "|" }
            return rest.isEmpty ? words.indices.contains(index + 1) ? words[index + 1] : nil : String(rest)
        }
    }

    private static func protectedName(_ name: String) -> Bool { Hardline.userFolders.contains { fnmatch(name, $0, FNM_CASEFOLD) == 0 } }

    /// The folders a word names, with `~`, `$HOME`, `//`, `.` and `..` resolved and a trailing glob that matches everything dropped; nil when it is only known at run time.
    private static func path(_ word: String, in cwd: [String]?) -> [String]? {
        var word = word
        for prefix in ["${HOME}", "$HOME", "~"] where word == prefix || word.hasPrefix(prefix + "/") { word = "/Users/~" + word.dropFirst(prefix.count); break }
        guard !word.isEmpty, !word.contains("$"), !word.hasPrefix("~"), var parts = word.hasPrefix("/") ? [] : cwd else { return nil }
        for part in word.split(separator: "/") {
            switch part {
            case ".": break
            case "..": if !parts.isEmpty { parts.removeLast() }
            default: parts.append(String(part))
            }
        }
        if let last = parts.last, last.contains("*"), last.allSatisfy({ ".*?[]!^".contains($0) }) { parts.removeLast() }
        return parts
    }

    private static func isRoot(_ parts: [String]) -> Bool {
        let lower = parts.map { $0.lowercased() }
        switch lower.count {
        case 0: return true
        case 1: return systemFolders.contains(lower[0])
        case 2: return lower[0] == "users"
        case 3: return lower[0] == "users" && (Hardline.userFolders.contains { $0.lowercased() == lower[2] } || lower[2].contains { "*?[".contains($0) } && protectedName(lower[2]))
        default: return false
        }
    }

    /// Splits on `;`, `&`, `|`, newlines and brackets outside quotes, and marks a segment a pipe fed.
    static func segments(_ text: String) -> [Segment] {
        var result: [Segment] = [], current = Segment(), word: String?, quote: Character?, braced = false
        func endWord() { if let finished = word { current.words.append(finished); word = nil } }
        func endSegment(piping: Bool = false) {
            endWord()
            if !current.words.isEmpty { result.append(current) }
            current = Segment(piped: piping)
        }
        var chars = text[...]
        while let c = chars.popFirst() {
            if let open = quote {
                if c == open { quote = nil } else if c == "\\", open == "\"", let escaped = chars.popFirst() { word = (word ?? "") + String(escaped) } else { word = (word ?? "") + String(c) }
                continue
            }
            if c == "{", word?.hasSuffix("$") == true { braced = true }
            if braced { word = (word ?? "") + String(c); braced = c != "}"; continue }
            switch c {
            case "'", "\"": quote = c; word = word ?? ""
            case "\\": if let escaped = chars.popFirst(), escaped != "\n" { word = (word ?? "") + String(escaped) }
            case " ", "\t": endWord()
            case "|": if chars.first == "|" { chars.removeFirst(); endSegment() } else { endSegment(piping: true) }
            case ";", "&", "\n", "(", ")", "`", "{", "}": endSegment()
            default: word = (word ?? "") + String(c)
            }
        }
        endSegment()
        return result
    }
}
