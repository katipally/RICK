import Darwin
import Foundation
import os
import RHome

/// Exit codes of the `rick` command. 130 follows a clean stop after Ctrl-C.
public enum Exit: Int32, Sendable {
    case completed = 0, failed = 1, usage = 2, engineDown = 3, denied = 4, needsApproval = 5, budget = 6, stopped = 7, modelUnavailable = 8, timeout = 9, needsUser = 10
    case interrupted = 130
}

/// Everything the CLI touches outside its own logic: streams, terminal, the app, signals. Tests replace the pieces they need.
public struct CLIEnvironment: Sendable {
    public var home: RickHome
    public var out: @Sendable (String) -> Void
    public var err: @Sendable (String) -> Void
    /// One line of input, or nil at end of input. Returns early when the calling task is cancelled.
    public var readLine: @Sendable () async -> String?
    /// Stdin is a person at a terminal, so approvals can be asked there.
    public var interactive: Bool
    /// Stdin and stdout are both a terminal, so a person is reading what is printed and typing the answers.
    public var terminal: Bool
    /// How long `rick approve` waits before it takes a typed y, so a key already being pressed cannot answer.
    public var armingDelay: Duration = .seconds(2)
    /// Columns of the terminal, or nil when output is piped.
    public var width: Int?
    public var color: Bool
    /// `cli:ttys004`, or `cli` without a terminal. Becomes the origin of every task this process starts.
    public var surface: String
    public var launchApp: @Sendable () async -> Bool
    public var appRunning: @Sendable () -> Bool
    /// One element per Ctrl-C.
    public var interrupts: AsyncStream<Void>
    /// Fixed socket path for tests; otherwise read from the home's endpoint file.
    public var socketPath: String?
    /// A cold start loads the database and model state before the socket opens.
    public var launchWait: Duration = .seconds(20)
    /// The process environment, read only for the few `RICK_*` values that `rick mcp serve` is launched with.
    public var variables: [String: String] = [:]

    public init(home: RickHome, out: @escaping @Sendable (String) -> Void, err: @escaping @Sendable (String) -> Void, readLine: @escaping @Sendable () async -> String?,
                interactive: Bool, width: Int?, color: Bool, surface: String, launchApp: @escaping @Sendable () async -> Bool, appRunning: @escaping @Sendable () -> Bool,
                interrupts: AsyncStream<Void>, socketPath: String? = nil, variables: [String: String] = [:], terminal: Bool? = nil) {
        self.terminal = terminal ?? interactive
        self.home = home; self.out = out; self.err = err; self.readLine = readLine; self.interactive = interactive; self.width = width; self.color = color
        self.surface = surface; self.launchApp = launchApp; self.appRunning = appRunning; self.interrupts = interrupts; self.socketPath = socketPath; self.variables = variables
    }

    /// The real process: stdout, stderr, stdin, Ctrl-C and `open -g` on the app that contains this command (`open -gb com.katipally.rick` when run from elsewhere).
    public static func live(environment: [String: String] = ProcessInfo.processInfo.environment) -> CLIEnvironment {
        let tty = isatty(1) == 1
        var size = winsize()
        let columns = tty && ioctl(1, TIOCGWINSZ, &size) == 0 && size.ws_col > 0 ? Int(size.ws_col) : nil
        let terminal = isatty(0) == 1 ? ttyname(0).map { String(cString: $0).replacingOccurrences(of: "/dev/", with: "") } : nil
        return CLIEnvironment(
            home: .resolved(environment: environment),
            out: { try? FileHandle.standardOutput.write(contentsOf: Data($0.utf8)) },
            err: { try? FileHandle.standardError.write(contentsOf: Data($0.utf8)) },
            readLine: { await Self.nextLine() },
            interactive: isatty(0) == 1 && isatty(2) == 1,
            width: columns,
            color: tty && environment["NO_COLOR"] == nil && environment["TERM"] != "dumb",
            surface: terminal.map { "cli:" + $0 } ?? "cli",
            launchApp: { await Self.openApp() },
            appRunning: { !Self.pids().isEmpty },
            interrupts: Self.sigint(), variables: environment, terminal: isatty(0) == 1 && isatty(1) == 1)
    }

    enum StdinLine: Equatable { case line(String), end, tooLong }

    /// Bytes read past a newline, kept per descriptor for the next call. `start` is where the unread part begins.
    private static let pending = OSAllocatedUnfairLock(initialState: [Int32: (bytes: [UInt8], start: Int)]())
    /// One read takes whatever is waiting, up to this much, instead of a syscall per byte.
    private static let readChunk = 64 << 10

    /// One line from `fd`, polled so a cancelled task returns. Past `limit` bytes it stops reading, so a runaway line costs at most `limit` plus one chunk of memory. O(n).
    static func stdinLine(fd: Int32 = 0, limit: Int = MCPServer.maxLine) async -> StdinLine {
        let (carried, start) = pending.withLock { $0.removeValue(forKey: fd) } ?? ([], 0)
        var bytes = carried
        var scanned = start
        var chunk = [UInt8](repeating: 0, count: readChunk)
        while true {
            if let newline = bytes[scanned...].firstIndex(of: 0x0A) {
                guard newline - start <= limit else { return .tooLong }
                let line = String(decoding: bytes[start..<newline], as: UTF8.self)
                if newline + 1 < bytes.count { let rest = bytes; pending.withLock { $0[fd] = (rest, newline + 1) } }
                return .line(line)
            }
            scanned = bytes.count
            guard bytes.count - start <= limit else { return .tooLong }
            guard !Task.isCancelled else { return .end }
            var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 0) != 0 else { try? await Task.sleep(for: .milliseconds(40)); continue }
            let count = read(fd, &chunk, readChunk)
            guard count > 0 else { return bytes.count == start ? .end : .line(String(decoding: bytes[start...], as: UTF8.self)) }
            bytes.append(contentsOf: chunk[..<count])
        }
    }

    /// A line past the limit ends the process: carrying on would hand `rick run -` a prompt with a hole in it.
    private static func nextLine() async -> String? {
        switch await stdinLine() {
        case .line(let line): return line
        case .end: return nil
        case .tooLong:
            FileHandle.standardError.write(Data("rick: an input line is longer than \(MCPServer.maxLine >> 20) MB, so Rick stopped reading. Send it in smaller pieces.\n".utf8))
            exit(Exit.usage.rawValue)
        }
    }

    /// The Rick.app this command is embedded in (`Contents/Helpers/rick`), so another copy on disk is never the one launched.
    private static var embeddingApp: URL? {
        guard let helper = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        let folder = helper.deletingLastPathComponent(), app = folder.deletingLastPathComponent().deletingLastPathComponent()
        return folder.lastPathComponent == "Helpers" && app.pathExtension == "app" ? app : nil
    }

    private static func openApp() async -> Bool {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = embeddingApp.map { ["-g", $0.path] } ?? ["-gb", "com.katipally.rick"]
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus == 0) }
            do { try process.run() } catch { continuation.resume(returning: false) }
        }
    }

    private static func pids() -> [Int32] {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-f", "Rick.app/Contents/MacOS/Rick"]
        process.standardOutput = pipe
        guard (try? process.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { Int32($0) }
    }

    private static func sigint() -> AsyncStream<Void> {
        AsyncStream { continuation in
            signal(SIGINT, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
            source.setEventHandler { continuation.yield() }
            continuation.onTermination = { _ in source.cancel() }
            source.resume()
        }
    }
}

enum Layout {
    /// Left-aligned columns. Every column but the last is as wide as its widest cell. On a narrow terminal the middle columns drop, right to left,
    /// until the last has room, and the last is cut with an ellipsis. Piped output keeps everything.
    static func table(_ header: [String], _ rows: [[String]], width: Int?) -> String {
        let all = [header] + rows.map { $0.map { String($0.prefix { !$0.isNewline }) } }
        var lead = Array(0..<header.count - 1)
        func used() -> Int { lead.reduce(0) { total, column in total + (all.map { $0[column].count }.max() ?? 0) + 2 } }
        if let width { while lead.count > 1, used() + 10 > width { lead.removeLast() } }
        let widths = lead.map { column in all.map { $0[column].count }.max() ?? 0 }
        return all.map { row in
            let head = zip(lead, widths).map { row[$0].padding(toLength: $1, withPad: " ", startingAt: 0) + "  " }.joined()
            var tail = row[header.count - 1]
            if let width, tail.count > max(width - used(), 10) { tail = String(tail.prefix(max(width - used(), 10) - 1)) + "…" }
            return head + tail
        }.joined(separator: "\n") + "\n"
    }

    /// Breaks each line at `width`, at a space when there is one, so nothing is cut off. Without a width the text is returned as it is.
    static func wrap(_ text: String, width: Int?) -> String {
        guard let width, width >= 8 else { return text }
        return text.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            var rows: [Substring] = [], rest = Substring(line)
            while rest.count > width {
                let head = rest.prefix(width)
                let cut = head.lastIndex(of: " ").map { head.distance(from: head.startIndex, to: $0) }.flatMap { $0 > 0 ? $0 : nil } ?? width
                rows.append(rest.prefix(cut)); rest = rest.dropFirst(cut).drop { $0 == " " }
            }
            return (rows + [rest]).joined(separator: "\n")
        }.joined(separator: "\n")
    }

    static func paint(_ text: String, _ code: String, _ on: Bool) -> String { on ? "\u{1B}[\(code)m\(text)\u{1B}[0m" : text }
}
