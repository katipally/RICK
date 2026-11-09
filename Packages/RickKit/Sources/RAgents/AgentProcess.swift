import Darwin
import Foundation
import os
import RHome

/// One CLI launch, already checked. The prompt never appears here: it travels over the CLI's own protocol, so it cannot become a flag.
struct AgentCommand: Sendable {
    let executable: URL
    let arguments: [String]
    let environment: [String: String]
    let directory: URL

    /// Words no flag Rick passes may contain. These are every way the two CLIs spell "do not ask" or "do not sandbox".
    private static let forbidden = ["dangerously", "bypass", "yolo", "skip-permissions", "full-auto", "approve-for-me", "danger-full-access", "auto_review", "allowedtools", "allowed-tools"]
    /// Flags that set approval or sandbox policy by themselves. Rick sets both over the protocol and reads them back, so none may be on the command line.
    private static let policyFlags: Set<String> = ["-a", "--ask-for-approval", "-s", "--sandbox", "-c", "--config", "--profile", "--settings"]

    /// Throws when any flag could grant the agent more than the owner allows. This is the only way a command line reaches a process.
    static func validate(_ arguments: [String]) throws {
        var previous = ""
        for argument in arguments {
            let lowered = argument.lowercased(), parts = lowered.split(separator: "=", maxSplits: 1).map(String.init)
            if argument.hasPrefix("-") {
                if policyFlags.contains(parts[0]) || forbidden.contains(where: lowered.contains) { throw AgentError.refused("Rick never passes \(argument) to an agent.") }
                if parts[0] == "--permission-mode", parts.count == 2, parts[1] != "default" { throw AgentError.refused("Rick only runs agents in the permission mode that asks.") }
            } else if previous == "--permission-mode", lowered != "default" {
                throw AgentError.refused("Rick only runs agents in the permission mode that asks.")
            }
            previous = lowered
        }
    }

    init(executable: URL, arguments: [String], environment: [String: String], directory: URL) throws {
        try Self.validate(arguments)
        self.executable = executable; self.arguments = arguments; self.environment = environment; self.directory = directory
    }
}

public enum AgentLocator {
    static let systemPath = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]

    /// The first executable called `binary` on the caller's PATH or in the places these CLIs install to. A Finder-launched app has almost no PATH, so the list matters.
    public static func find(_ binary: String, environment: [String: String] = ProcessInfo.processInfo.environment, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        let nvm = home.appendingPathComponent(".nvm/versions/node")
        let versions = ((try? FileManager.default.contentsOfDirectory(atPath: nvm.path)) ?? []).sorted(by: >).map { nvm.appendingPathComponent($0 + "/bin").path }
        let fixed = [".local/bin", ".claude/local", ".bun/bin", ".npm-global/bin", ".volta/bin"].map { home.appendingPathComponent($0).path } + ["/opt/homebrew/bin", "/usr/local/bin"]
        let searched = (environment["PATH"] ?? "").split(separator: ":").map(String.init) + fixed + versions
        return searched.map { URL(fileURLWithPath: $0).appendingPathComponent(binary) }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Only what the CLI needs to run and reach its own login. Rick's keys, API keys and the shell's secrets stay behind. PATH starts at the binary's folder so an npm shim finds its `node`.
    static func environment(for executable: URL, base: [String: String] = ProcessInfo.processInfo.environment, extra: [String: String] = [:]) -> [String: String] {
        let keep: Set<String> = ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "TZ", "CODEX_HOME", "CLAUDE_CONFIG_DIR", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME",
                                 "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "all_proxy", "no_proxy", "SSL_CERT_FILE", "NODE_EXTRA_CA_CERTS", "__CF_USER_TEXT_ENCODING"]
        var result = base.filter { keep.contains($0.key) }
        result["PATH"] = ([executable.deletingLastPathComponent().path] + systemPath + ["/opt/homebrew/bin", "/usr/local/bin"]).joined(separator: ":")
        result["TERM"] = "dumb"; result["NO_COLOR"] = "1"
        return result.merging(extra) { _, new in new }
    }
}

/// Process ids of agents Rick started, so a Rick that was killed hard cannot leave them running: the next launch reaps what is still alive.
public struct AgentLedger: Sendable {
    private struct Entry: Codable { var pid: Int32; var started: Int }
    private static let lock = OSAllocatedUnfairLock()
    /// Agents this process started and has not seen end, with their start times, so `killAll` needs no file read.
    private static let live = OSAllocatedUnfairLock(initialState: [pid_t: Int]())
    private let file: URL

    public init(home: RickHome) { file = home.run.appendingPathComponent("agents.json") }

    func add(_ pid: pid_t) {
        let started = Self.startTime(pid) ?? 0
        Self.live.withLock { $0[pid] = started }
        Self.lock.withLock { write(read() + [Entry(pid: pid, started: started)]) }
    }
    func remove(_ pid: pid_t) {
        Self.live.withLock { $0[pid] = nil }
        Self.lock.withLock { write(read().filter { $0.pid != pid }) }
    }

    /// SIGKILLs the process group of every agent this process still runs, without waiting. For a quit that ran out of time. A pid counts only if its start time matches. O(agents).
    public static func killAll() {
        for (pid, started) in live.withLock({ $0 }) where started != 0 && startTime(pid) == started { killpg(pid, SIGKILL) }
    }

    /// Kills agents a dead Rick left behind. A pid counts only if its start time matches, so a reused pid is never touched. Returns how many were stopped.
    @discardableResult
    public func reapStale(grace: Duration = .seconds(2)) async -> Int {
        let stale = Self.lock.withLock { () -> [Entry] in let all = read(); write([]); return all.filter { Self.startTime($0.pid) == $0.started && $0.started != 0 } }
        stale.forEach { killpg($0.pid, SIGTERM) }
        let end = ContinuousClock.now + grace
        while ContinuousClock.now < end, stale.contains(where: { Self.startTime($0.pid) == $0.started }) { try? await Task.sleep(for: .milliseconds(50)) }
        stale.filter { Self.startTime($0.pid) == $0.started }.forEach { killpg($0.pid, SIGKILL) }
        return stale.count
    }

    private func read() -> [Entry] { (try? JSONDecoder().decode([Entry].self, from: Data(contentsOf: file))) ?? [] }
    private func write(_ entries: [Entry]) {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? JSONEncoder().encode(entries).write(to: file, options: .atomic)
    }

    static func startTime(_ pid: pid_t) -> Int? {
        var info = proc_bsdinfo()
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 ? Int(info.pbi_start_tvsec) : nil
    }
}

/// A running CLI that leads its own process group, so stopping it stops what it started. Output is read on one thread and cut into lines.
final class AgentProcess: Sendable {
    static let maxLine = 1 << 20
    static let maxTotal = 64 << 20
    private struct State { var status: Int32?; var stderr = Data(); var overflowed = false; var inputClosed = false }

    let pid: pid_t
    /// Complete stdout lines. A line over `maxLine` arrives cut, which no JSON parser accepts, so it is skipped rather than half-read.
    let lines: AsyncStream<Data>
    private let exits: AsyncStream<Int32>
    private let input: Int32
    private let writer = DispatchQueue(label: "rick.agent.stdin")
    private let state = OSAllocatedUnfairLock(initialState: State())

    var overflowed: Bool { state.withLock { $0.overflowed } }
    /// The last few KB the CLI wrote to stderr, for an honest failure message.
    var stderrTail: String { state.withLock { String(decoding: $0.stderr, as: UTF8.self) }.trimmingCharacters(in: .whitespacesAndNewlines) }

    init(_ command: AgentCommand, ledger: AgentLedger? = nil) throws {
        var toChild: [Int32] = [0, 0], fromChild: [Int32] = [0, 0], errors: [Int32] = [0, 0]
        guard pipe(&toChild) == 0, pipe(&fromChild) == 0, pipe(&errors) == 0 else { throw AgentError.failedToStart("Could not open pipes: \(String(cString: strerror(errno)))") }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        posix_spawn_file_actions_adddup2(&actions, toChild[0], 0)
        posix_spawn_file_actions_adddup2(&actions, fromChild[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errors[1], 2)
        posix_spawn_file_actions_addchdir(&actions, command.directory.path)
        // Own group so stopping it reaches grandchildren; default signals so nothing Rick ignores or blocks (SIGTERM, SIGPIPE) is inherited.
        var none = sigset_t(), every = sigset_t()
        sigemptyset(&none); sigfillset(&every)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setsigdefault(&attributes, &every)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
        posix_spawnattr_setpgroup(&attributes, 0)
        let argv = ([command.executable.path] + command.arguments).map { strdup($0) } + [nil]
        let envp = command.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var child: pid_t = 0
        let code = posix_spawn(&child, command.executable.path, &actions, &attributes, argv, envp)
        close(toChild[0]); close(fromChild[1]); close(errors[1])
        guard code == 0 else {
            close(toChild[1]); close(fromChild[0]); close(errors[0])
            throw AgentError.failedToStart("Could not start \(command.executable.lastPathComponent): \(String(cString: strerror(code)))")
        }
        pid = child
        input = toChild[1]
        _ = fcntl(input, F_SETNOSIGPIPE, 1)
        let (lines, lineSink) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        let (exits, exitSink) = AsyncStream<Int32>.makeStream(bufferingPolicy: .unbounded)
        self.lines = lines; self.exits = exits
        ledger?.add(child)
        let state = state, out = fromChild[0], err = errors[0], leader = child
        DispatchQueue.global().async { Self.pump(pid: leader, out: out, err: err, state: state, lines: lineSink, exits: exitSink, ledger: ledger) }
    }

    /// Cost is O(bytes read). Ends when stdout closes, or when the child has exited and its pipes are quiet, which covers a grandchild that kept the pipe open.
    private static func pump(pid: pid_t, out: Int32, err: Int32, state: OSAllocatedUnfairLock<State>, lines: AsyncStream<Data>.Continuation, exits: AsyncStream<Int32>.Continuation, ledger: AgentLedger?) {
        for fd in [out, err] { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }
        var partial = Data(), total = 0, buffer = [UInt8](repeating: 0, count: 64 * 1024), open = true
        func drain(_ fd: Int32, _ consume: (UnsafeBufferPointer<UInt8>) -> Void) -> Bool {
            while total <= maxTotal {
                let count = read(fd, &buffer, buffer.count)
                if count > 0 { buffer.withUnsafeBufferPointer { consume(UnsafeBufferPointer(rebasing: $0[0..<count])) } } else if count < 0 && errno == EINTR { continue } else { return count != 0 }
            }
            return true
        }
        while open {
            var watched = [pollfd(fd: out, events: Int16(POLLIN), revents: 0), pollfd(fd: err, events: Int16(POLLIN), revents: 0)]
            poll(&watched, 2, 100)
            var gotData = false
            let stdoutOpen = drain(out) { chunk in
                gotData = true
                total += chunk.count
                var offset = 0
                while offset < chunk.count {
                    let end = memchr(chunk.baseAddress! + offset, 0x0A, chunk.count - offset).map { chunk.baseAddress!.distance(to: $0.assumingMemoryBound(to: UInt8.self)) } ?? chunk.count
                    partial.append(UnsafeBufferPointer(rebasing: chunk[offset..<min(end, offset + max(maxLine - partial.count, 0))]))
                    if end < chunk.count { lines.yield(partial); partial.removeAll(keepingCapacity: true) }
                    offset = end + 1
                }
            }
            _ = drain(err) { chunk in let bytes = Data(chunk); state.withLock { $0.stderr = Data(($0.stderr + bytes).suffix(8 * 1024)) } }
            if total > maxTotal {
                state.withLock { $0.overflowed = true; if $0.status == nil { killpg(pid, SIGKILL) } }
                open = false
            } else if !stdoutOpen {
                open = false
            } else if !gotData {
                var info = siginfo_t()
                if waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid != 0 { open = false }
            }
        }
        if !partial.isEmpty { lines.yield(partial) }
        _ = drain(err) { chunk in let bytes = Data(chunk); state.withLock { $0.stderr = Data(($0.stderr + bytes).suffix(8 * 1024)) } }
        close(out); close(err)
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) < 0 && errno == EINTR {}
        // The status is read before anything else is sent, so a later SIGKILL cannot rewrite how the leader ended.
        let code = info.si_code == CLD_EXITED ? info.si_status : 128 + info.si_status
        // Kill the group while the leader is still a zombie, so the pid cannot be reused first; then reap under the same lock that guards every signal.
        state.withLock { locked in
            killpg(pid, SIGKILL)
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            locked.status = code
        }
        ledger?.remove(pid)
        lines.finish()
        exits.yield(code); exits.finish()
    }

    /// Writes one line to the CLI's stdin. Writes queue on their own thread, so a CLI that stops reading never blocks the caller.
    func send(_ line: Data) {
        let fd = input
        writer.async { [state] in
            guard !state.withLock({ $0.inputClosed }) else { return }
            var bytes = Array(line) + [0x0A], offset = 0
            while offset < bytes.count {
                let written = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + offset, bytes.count - offset) }
                if written > 0 { offset += written } else if errno != EINTR { return }
            }
        }
    }

    func closeInput() {
        let fd = input
        writer.async { [state] in
            let first = state.withLock { locked in defer { locked.inputClosed = true }; return !locked.inputClosed }
            if first { close(fd) }
        }
    }

    func signal(_ number: Int32) { state.withLock { if $0.status == nil { kill(pid, number) } } }

    func waitForExit() async -> Int32 {
        if let status = state.withLock({ $0.status }) { return status }
        for await status in exits { return status }
        return state.withLock { $0.status } ?? -1
    }

    /// Closes stdin, asks the whole group to end, and kills it if it has not gone after `grace`. O(1) plus the wait.
    func stop(grace: Duration = .seconds(3)) async {
        closeInput()
        state.withLock { if $0.status == nil { killpg(pid, SIGTERM) } }
        let end = ContinuousClock.now + grace
        while ContinuousClock.now < end, state.withLock({ $0.status }) == nil { try? await Task.sleep(for: .milliseconds(20)) }
        state.withLock { if $0.status == nil { killpg(pid, SIGKILL) } }
        _ = await waitForExit()
    }
}
