import Foundation

/// Runs a shell command under macOS `sandbox-exec`: no writes outside the folders it is given, and no network unless the command needs it. Reads stay open.
/// Apple deprecates the tool but still ships it, and a command can leave the sandbox through another process such as `open` or `osascript`,
/// so this narrows what a mistake can do and is never a guarantee.
public struct ShellSandbox: Sendable {
    static let executable = "/usr/bin/sandbox-exec"
    /// Folders the command may write to.
    var writable: [URL]
    /// Folders it may not write to even when they sit inside a writable one, such as credentials.
    var denied: [URL]

    /// False where macOS no longer ships the tool; the sandbox switch then does nothing.
    public static var isAvailable: Bool { FileManager.default.isExecutableFile(atPath: executable) }

    func wrap(_ program: String, _ arguments: [String], network: Bool) -> (program: String, arguments: [String]) {
        (Self.executable, ["-p", profile(network: network), program] + arguments)
    }

    func profile(network: Bool) -> String {
        var rules = ["(version 1)", "(allow default)", "(deny file-write*)",
                     "(allow file-write* \(Self.subpaths(writable)) (literal \"/dev/null\") (literal \"/dev/dtracehelper\") (literal \"/dev/tty\") (regex #\"^/dev/ttys[0-9]+$\"))"]
        if !denied.isEmpty { rules.append("(deny file-write* \(Self.subpaths(denied)))") }
        if !network { rules.append("(deny network*)") }
        return rules.joined(separator: "\n")
    }

    /// The profile matches real paths, so a symlink such as `/tmp` is followed first.
    private static func subpaths(_ urls: [URL]) -> String {
        urls.map { url in
            var path = url.path
            if let resolved = realpath(path, nil) { path = String(cString: resolved); free(resolved) }
            return "(subpath \"" + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\")"
        }.joined(separator: " ")
    }
}
