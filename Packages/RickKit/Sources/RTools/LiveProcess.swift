import Darwin
import Foundation
import RToolsCore
import os

public struct LiveProcessRunner: ProcessRunning {
    public init() {}

    public func run(_ spec: ProcessSpec) async throws -> ProcessResult {
        try Task.checkCancellation()
        let child = try Child.spawn(spec)
        let timedOut = OSAllocatedUnfairLock(initialState: false)
        let timer = Task {
            try await Task.sleep(for: spec.timeout)
            timedOut.withLock { $0 = true }
            if spec.grace > .zero {
                child.terminate()
                try await Task.sleep(for: spec.grace)
            }
            child.kill()
        }
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async { continuation.resume(returning: child.collect(maxBytes: spec.maxBytes, tailBytes: spec.tailBytes)) }
            }
        } onCancel: { child.kill() }
        timer.cancel()
        try Task.checkCancellation()
        return ProcessResult(status: result.status, output: String(decoding: result.output, as: UTF8.self),
                             droppedBytes: result.dropped, timedOut: timedOut.withLock { $0 }, tail: Self.text(result.tail))
    }
}

extension LiveProcessRunner {
    /// A window cut at a byte boundary can start inside a character; those continuation bytes are dropped rather than shown as replacement marks.
    fileprivate static func text(_ window: Data) -> String { String(decoding: window.drop { $0 & 0xC0 == 0x80 }, as: UTF8.self) }
}

/// A spawned process leading its own group, so killing it also kills what it started.
private final class Child: Sendable {
    let pid: pid_t
    private let readEnd: Int32
    private let reaped = OSAllocatedUnfairLock(initialState: false)

    private init(pid: pid_t, readEnd: Int32) { self.pid = pid; self.readEnd = readEnd }

    static func spawn(_ spec: ProcessSpec) throws -> Child {
        var pipeEnds: [Int32] = [0, 0]
        guard pipe(&pipeEnds) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, pipeEnds[1], 1)
        posix_spawn_file_actions_adddup2(&actions, pipeEnds[1], 2)
        if let directory = spec.directory { posix_spawn_file_actions_addchdir(&actions, directory.path) }
        // Own group so killpg reaches grandchildren; CLOEXEC_DEFAULT so concurrent runs never inherit each other's pipes.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attributes, 0)

        let argv = ([spec.executable] + spec.arguments).map { strdup($0) } + [nil]
        let envp = (spec.environment ?? ProcessInfo.processInfo.environment).map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var pid: pid_t = 0
        let code = posix_spawn(&pid, spec.executable, &actions, &attributes, argv, envp)
        close(pipeEnds[1])
        guard code == 0 else {
            close(pipeEnds[0])
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return Child(pid: pid, readEnd: pipeEnds[0])
    }

    func terminate() {
        reaped.withLock { if !$0 { killpg(pid, SIGTERM) } }
    }

    func kill() {
        reaped.withLock { if !$0 { killpg(pid, SIGKILL) } }
    }

    /// Blocks until the output closes or the child exits, whichever is first: a daemon that kept the pipe open must not hold the call forever.
    /// Memory is `maxBytes` plus at most twice `tailBytes`; the tail window is trimmed back to `tailBytes` once it doubles, so O(output) overall.
    func collect(maxBytes: Int, tailBytes: Int) -> (status: Int32, output: Data, dropped: Int, tail: Data) {
        var output = Data(), dropped = 0, tail = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        _ = fcntl(readEnd, F_SETFL, fcntl(readEnd, F_GETFL) | O_NONBLOCK)
        var exited = false
        while true {
            let count = read(readEnd, &buffer, buffer.count)
            if count > 0 {
                let room = max(maxBytes - output.count, 0)
                output.append(contentsOf: buffer[0..<min(count, room)])
                dropped += max(count - room, 0)
                if tailBytes > 0 {
                    tail.append(contentsOf: buffer[0..<count])
                    if tail.count > 2 * tailBytes { tail = Data(tail.suffix(tailBytes)) }
                }
            } else if count == 0 {
                break
            } else if errno == EAGAIN {
                if exited { break }
                var watched = pollfd(fd: readEnd, events: Int16(POLLIN), revents: 0)
                poll(&watched, 1, 50)
                var info = siginfo_t()
                exited = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid != 0
            } else if errno != EINTR {
                break
            }
        }
        close(readEnd)
        // Wait without reaping, then reap under the lock so kill() never targets a recycled pid.
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) < 0 && errno == EINTR {}
        let raw: Int32 = reaped.withLock { flag in
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            flag = true
            return status
        }
        let signal = raw & 0x7f
        return (signal == 0 ? (raw >> 8) & 0xff : 128 + signal, output, dropped, Data(tail.suffix(tailBytes)))
    }
}
