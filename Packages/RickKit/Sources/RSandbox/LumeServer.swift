import Darwin
import Foundation
import os

enum Lume {
    /// An app launched by launchd has a short PATH, so the places lume's own installer uses (libs/lume/scripts/install.sh) are searched too.
    static func binary(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let folders = (environment["PATH"] ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") } + ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        return folders.lazy.map { URL(filePath: $0).appending(path: "lume") }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}

/// A `lume serve` that Rick started, leading its own process group. The VMs run inside that process, so ending the group ends them too.
final class LumeServer: Sendable {
    private let pid = OSAllocatedUnfairLock<pid_t?>(initialState: nil)

    var isRunning: Bool { pid.withLock { $0 != nil } }

    func start(binary: URL, port: Int) throws {
        guard !isRunning else { return }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        for descriptor: Int32 in 0...2 { posix_spawn_file_actions_addopen(&actions, descriptor, "/dev/null", descriptor == 0 ? O_RDONLY : O_WRONLY, 0) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attributes, 0)
        let argv = [binary.path, "serve", "--port", "\(port)"].map { strdup($0) } + [nil]
        let envp = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var child: pid_t = 0
        let code = posix_spawn(&child, binary.path, &actions, &attributes, argv, envp)
        guard code == 0 else { throw SandboxError.lume("could not start lume serve (\(String(cString: strerror(code))))") }
        let leader = child
        pid.withLock { $0 = leader }
        let watch = DispatchSource.makeProcessSource(identifier: leader, eventMask: .exit, queue: .global())
        watch.setEventHandler { [pid] in
            var status: Int32 = 0
            waitpid(leader, &status, WNOHANG)
            pid.withLock { if $0 == leader { $0 = nil } }
            watch.cancel()
        }
        watch.activate()
    }

    /// Asks the group to end and kills it after `grace` if it is still there. Returns at once: the exit watcher reaps.
    func stop(grace: Duration = .seconds(3)) {
        guard let leader = pid.withLock({ $0 }) else { return }
        killpg(leader, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(Int(grace / .milliseconds(1)))) { [pid] in
            if pid.withLock({ $0 == leader }) { killpg(leader, SIGKILL) }
        }
    }

    /// For a quit that is out of time.
    func kill() {
        if let leader = pid.withLock({ $0 }) { killpg(leader, SIGKILL) }
    }
}
