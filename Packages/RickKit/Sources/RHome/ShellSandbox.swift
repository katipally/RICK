import Foundation

/// How far the operating system cuts down what a shell command can touch. `standard` reads widely and writes to the work folder, temp and dev caches;
/// `strict` writes only to the work folder and temp and reaches nothing off this Mac; `off` runs with the person's full rights. Unattended runs always get `strict`.
public enum ShellSandboxMode: String, Codable, Sendable, CaseIterable { case standard, strict, off }

/// The Seatbelt profile (`sandbox-exec -p`) a shell command runs under. Every child of the shell inherits it and none can lift it.
public enum ShellSandbox {
    public static let executable = "/usr/bin/sandbox-exec"

    /// Where dev tools keep downloads and build output, relative to home. Writable in `standard` so a build or install just works.
    public static let caches = ["Library/Caches", ".cache", ".npm", ".cargo", ".rustup", "go", ".bun", "Library/pnpm", ".gradle", ".m2", ".yarn", "Library/Developer", "Library/org.swift.swiftpm"]
    /// Tool install folders inside those caches, relative to home. Never writable, so nothing the sandbox drops there runs later outside it.
    public static let binFolders = [".cargo/bin", "go/bin", ".bun/bin", ".npm-global/bin", ".local/bin"]
    /// Keychain daemons: `SecurityServer` serves the login keychain, the other two serve the data-protection keychain. `trustd` stays open since TLS needs it.
    public static let keychainServices = ["com.apple.SecurityServer", "com.apple.securityd.xpc", "com.apple.securityd.general"]
    /// Apps an Apple event could use to run code outside the sandbox: terminals, script runners and keystroke injection.
    public static let scriptableApps = ["com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "com.github.wez.wezterm", "io.alacritty", "com.apple.ScriptEditor2", "com.apple.Automator", "com.apple.shortcuts", "com.apple.shortcuts.events", "com.apple.systemevents", "com.apple.finder"]
    /// Private data beyond `FilePaths.secretFolders`, relative to home.
    public static let hiddenInHome = ["Library/Messages", "Library/Mail", ".git-credentials", ".azure"]
    /// What in Rick's own folder holds tokens, logins and private history, relative to it. Skills and the rest stay readable.
    public static let hiddenInRick = ["run", "browser", "sources", "data", "history", "meetings", "undo", "backups", "settings.json", "mcp.json", "telegram.json"]

    /// The profile text. Paths are absolute and already resolved through symlinks, since Seatbelt matches the real path. O(paths).
    /// Every rule that opens something comes first, then the carve-outs, and `hidden` comes last, so a secret stays shut inside a folder that is otherwise open.
    /// Home or a folder above it is never opened as a whole, whether it is the work folder or a grant: asking for it opens nothing.
    public static func profile(_ mode: ShellSandboxMode, directory: String, grants: [String], hidden: [String], home: String, temporary: [String]) -> String {
        guard mode != .off else { return "(version 1)\n(allow default)" }
        let narrow = { (path: String) in path != "/" && path != home && !home.hasPrefix(path + "/") }
        let inHome = { (folders: [String]) in folders.map { home + "/" + $0 } }
        let writable = temporary + [directory].filter(narrow) + (mode == .standard ? grants.filter(narrow) + inHome(caches) : [])
        var rules = [
            "(version 1)", "(deny default)",
            "(allow process-exec)", "(allow process-fork)", "(allow signal (target same-sandbox))", "(allow process-info* (target same-sandbox))",
            "(allow sysctl-read)", "(allow user-preference-read)", "(allow ipc-posix-shm)", "(allow ipc-posix-sem)", "(allow pseudo-tty)", "(allow file-ioctl)",
            "(allow mach-lookup)", "(allow file-read*)",
            "(allow file-write* \(subpaths(writable)))",
            #"(allow file-write* (literal "/dev/null") (literal "/dev/zero") (literal "/dev/tty") (literal "/dev/dtracehelper") (regex #"^/dev/ttys[0-9]+$") (regex #"^/dev/fd/[0-9]+$"))"#,
            mode == .standard ? "(allow network*)" : #"(allow network* (remote ip "localhost:*") (local ip "localhost:*"))"#,
        ]
        rules += [
            "(deny mach-lookup (global-name \(list(keychainServices))))",
            "(allow appleevent-send)", "(deny appleevent-send (appleevent-destination \(list(scriptableApps))))",
            // `shortcuts run` starts a shortcut's Run Shell Script action with no Apple event, so the rule above does not stop it.
            #"(deny process-exec (literal "/usr/bin/shortcuts"))"#,
            "(deny file-write* \(subpaths(inHome(binFolders))))",
        ]
        if !hidden.isEmpty { rules.append("(deny file-read* file-write* \(subpaths(hidden)))") }
        return rules.joined(separator: "\n")
    }

    /// Whether a failed run's output reads like the sandbox stopped it, for the offer to run it outside. A guess: a permission error of the command's own looks the same, so the person decides.
    /// `strict` has no DNS or network, so a failed lookup or connection counts there too. O(output).
    public static func blocked(_ output: String, status: Int32, mode: ShellSandboxMode) -> Bool {
        guard status != 0, mode != .off else { return false }
        let text = output.lowercased()
        let network = ["could not resolve host", "nodename nor servname", "failed to connect", "couldn't connect", "network is unreachable"]
        return (["operation not permitted", "sandbox_apply", "sandbox-exec"] + (mode == .strict ? network : [])).contains { text.contains($0) }
    }

    private static func subpaths(_ paths: [String]) -> String { paths.map { "(subpath \(quoted($0)))" }.joined(separator: " ") }

    private static func list(_ names: [String]) -> String { names.map(quoted).joined(separator: " ") }

    /// A path as an SBPL string: backslash and quote are escaped, and a control character is written out, so a name cannot end the string early.
    static func quoted(_ path: String) -> String {
        "\"" + path.unicodeScalars.reduce(into: "") { text, scalar in
            switch scalar {
            case "\\": text += "\\\\"
            case "\"": text += "\\\""
            case "\n": text += "\\n"
            case "\r": text += "\\r"
            case "\t": text += "\\t"
            default: text.unicodeScalars.append(scalar)
            }
        } + "\""
    }
}
