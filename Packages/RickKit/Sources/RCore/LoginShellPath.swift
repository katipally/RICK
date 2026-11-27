#if os(macOS)
import Foundation

/// The PATH the person's terminal has, which a Finder-launched app does not inherit. Version managers (nvm, fnm, asdf, mise, volta) put `node` and friends there.
public enum LoginShellPath {
    /// A login shell that sources slow rc files can take a while; past this the known folders and the app's own PATH are used instead.
    static let timeout = Duration.seconds(3)
    private static let marker = "<<rick-path>>"

    /// Login PATH first, then this process's PATH, then `knownDirs`, without repeats. Resolved once per process: the first call may wait up to `timeout`.
    public static let directories: [String] = merged(login: discover(), current: ProcessInfo.processInfo.environment["PATH"], home: NSHomeDirectory())
    public static var value: String { directories.joined(separator: ":") }

    /// Where tools install to even when no shell reports them. fnm and nvm switch per shell, so they are found through the login PATH instead.
    public static func knownDirs(home: String) -> [String] {
        [".local/bin", "bin", ".claude/local", ".bun/bin", ".npm-global/bin", ".volta/bin", ".asdf/shims", ".local/share/mise/shims", ".local/share/fnm/aliases/default/bin", "Library/Application Support/fnm/aliases/default/bin"].map { home + "/" + $0 } + ["/opt/homebrew/bin", "/usr/local/bin"]
    }

    /// O(total entries), first occurrence wins.
    static func merged(login: [String], current: String?, home: String) -> [String] {
        var seen = Set<String>()
        return (login + (current ?? "").split(separator: ":").map(String.init) + knownDirs(home: home)).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// The PATH a login shell prints, or empty when the shell is missing, fails or is too slow. Markers cut off whatever an rc file prints around it.
    static func discover(shell: String = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh", timeout: Duration = timeout) -> [String] {
        guard FileManager.default.isExecutableFile(atPath: shell) else { return [] }
        let process = Process(), pipe = Pipe(), done = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-l", "-c", "printf '\(marker)%s\(marker)' \"$PATH\""]
        process.standardOutput = pipe; process.standardError = FileHandle.nullDevice; process.standardInput = FileHandle.nullDevice
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return [] }
        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        guard done.wait(timeout: .now() + seconds) == .success else { process.terminate(); return [] }
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard let start = text.range(of: marker), let end = text.range(of: marker, range: start.upperBound..<text.endIndex) else { return [] }
        return text[start.upperBound..<end.lowerBound].split(separator: ":").map(String.init)
    }
}
#endif
