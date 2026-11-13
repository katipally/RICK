import Darwin
import Foundation
import os
import RChat

struct CDPEvent: Sendable {
    var method: String
    var params: JSONValue
    var session: String?
}

struct CDPError: Error, LocalizedError, Equatable {
    var message: String
    var errorDescription: String? { message }
}

/// The browser's command channel: JSON messages in both directions. `PipeTransport` is the real one.
struct CDPLink: Sendable {
    var send: @Sendable (Data) throws -> Void
    var incoming: AsyncStream<Data>
}

/// Chrome DevTools Protocol over one link. Replies are matched by id; events are delivered in arrival order,
/// before any later reply is handed back, so state they update is current by the time a command returns.
actor CDPConnection {
    private let link: CDPLink
    private var nextID = 0
    private var pending: [Int: CheckedContinuation<JSONValue, any Error>] = [:]
    private var timers: [Int: Task<Void, Never>] = [:]
    private var handler: (@Sendable (CDPEvent) -> Void)?
    private(set) var isOpen = true

    init(_ link: CDPLink) {
        self.link = link
        Task { await self.receive() }
    }

    func onEvent(_ handler: @escaping @Sendable (CDPEvent) -> Void) { self.handler = handler }

    func send(_ method: String, _ params: [String: any Sendable] = [:], session: String? = nil, timeout: Duration = .seconds(30)) async throws -> JSONValue {
        guard isOpen else { throw CDPError(message: "The browser is not running.") }
        nextID += 1
        let id = nextID
        var message: [String: any Sendable] = ["id": id, "method": method, "params": params]
        if let session { message["sessionId"] = session }
        let data = try JSONSerialization.data(withJSONObject: message)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(throwing: CancellationError()) }
                pending[id] = continuation
                timers[id] = Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    await self?.finish(id, .failure(CDPError(message: "\(method) timed out.")))
                }
                do { try link.send(data) } catch { finish(id, .failure(CDPError(message: "The browser is not running."))) }
            }
        } onCancel: {
            Task { await self.finish(id, .failure(CancellationError())) }
        }
    }

    private func finish(_ id: Int, _ result: Result<JSONValue, any Error>) {
        timers.removeValue(forKey: id)?.cancel()
        pending.removeValue(forKey: id)?.resume(with: result)
    }

    private func receive() async {
        let decoder = JSONDecoder()
        for await data in link.incoming {
            guard let message = try? decoder.decode(JSONValue.self, from: data) else { continue }
            if case .number(let id)? = message["id"] {
                if let reason = message["error"]?["message"]?.string { finish(Int(id), .failure(CDPError(message: reason))) }
                else { finish(Int(id), .success(message["result"] ?? .null)) }
            } else if let method = message["method"]?.string {
                handler?(CDPEvent(method: method, params: message["params"] ?? .null, session: message["sessionId"]?.string))
            }
        }
        isOpen = false
        for id in Array(pending.keys) { finish(id, .failure(CDPError(message: "The browser was closed."))) }
    }
}

/// A browser process started with `--remote-debugging-pipe`: commands go in on file descriptor 3 and replies come
/// out on 4, NUL-terminated. No port is opened, so no other process can attach.
final class PipeTransport: Sendable {
    let pid: pid_t
    let link: CDPLink
    private let writer: Int32
    private let reader: FileHandle
    private let alive = OSAllocatedUnfairLock(initialState: true)
    /// How many times `finish` has re-checked the process: about 20 a second when it sleeps between checks, unbounded if it spins.
    let polls = OSAllocatedUnfairLock(initialState: 0)
    private let exitWatcher: any DispatchSourceProcess

    static func spawn(_ executable: String, arguments: [String]) throws -> PipeTransport {
        var commands = [Int32](repeating: -1, count: 2), replies = [Int32](repeating: -1, count: 2)
        guard pipe(&commands) == 0, pipe(&replies) == 0 else { throw ChatError.unavailable("Could not start the browser (no pipe).") }
        // Out of the 0 to 4 range so the dup2 onto 3 and 4 below never maps a descriptor onto itself.
        let (commandsRead, commandsWrite, repliesRead, repliesWrite) = (high(commands[0]), high(commands[1]), high(replies[0]), high(replies[1]))
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions); posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, commandsRead, 3)
        posix_spawn_file_actions_adddup2(&actions, repliesWrite, 4)
        // Only the descriptors set up above reach the browser; its own process group keeps a terminal Ctrl-C from reaching it.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attributes, 0)
        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let environment = ProcessInfo.processInfo.environment.map { strdup($0.key + "=" + $0.value) } + [nil]
        defer { argv.forEach { free($0) }; environment.forEach { free($0) } }
        var pid: pid_t = 0
        let status = posix_spawn(&pid, executable, &actions, &attributes, argv, environment)
        close(commandsRead); close(repliesWrite)
        guard status == 0 else {
            close(commandsWrite); close(repliesRead)
            throw ChatError.unavailable("Could not start the browser (error \(status)).")
        }
        _ = fcntl(commandsWrite, F_SETNOSIGPIPE, 1)
        return PipeTransport(pid: pid, writer: commandsWrite, reader: repliesRead)
    }

    private init(pid: pid_t, writer: Int32, reader: Int32) {
        self.pid = pid; self.writer = writer
        let handle = FileHandle(fileDescriptor: reader, closeOnDealloc: true)
        self.reader = handle
        let buffer = OSAllocatedUnfairLock(initialState: Data())
        let stream = AsyncStream<Data> { continuation in
            handle.readabilityHandler = { handle in
                let chunk = handle.availableData
                guard !chunk.isEmpty else { handle.readabilityHandler = nil; continuation.finish(); return }
                for message in buffer.withLock({ buffer -> [Data] in
                    buffer.append(chunk)
                    var found: [Data] = []
                    while let end = buffer.firstIndex(of: 0) { found.append(Data(buffer[buffer.startIndex..<end])); buffer.removeSubrange(buffer.startIndex...end) }
                    return found
                }) { continuation.yield(message) }
            }
        }
        let alive = alive
        let watcher = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        watcher.setEventHandler {
            var status: Int32 = 0
            waitpid(pid, &status, 0)
            alive.withLock { $0 = false }
            watcher.cancel()
        }
        watcher.activate()
        exitWatcher = watcher
        link = CDPLink(send: { [writer] message in
            let data = message + [0]
            var sent = 0
            while sent < data.count {
                let count = data.withUnsafeBytes { write(writer, $0.baseAddress! + sent, data.count - sent) }
                if count < 0, errno != EINTR { throw CDPError(message: "The browser is not running.") }
                if count > 0 { sent += count }
            }
        }, incoming: stream)
    }

    deinit { close(writer) }

    var isRunning: Bool { alive.withLock { $0 } }

    /// Waits for a browser that was asked to quit, then terminates it and its helper processes if they linger.
    func finish(grace: Duration = .seconds(3)) async {
        // Unstructured on purpose: a cancelled caller would make every sleep throw at once, turning the waits into a busy loop.
        await Task {
            await self.wait(grace) { !self.isRunning }
            for signal in [SIGTERM, SIGKILL] where self.isRunning || self.groupAlive {
                kill(-self.pid, signal)
                await self.wait(.seconds(2)) { !self.isRunning && !self.groupAlive }
            }
        }.value
    }

    /// The browser leads its own process group, so the group is every helper it started.
    private var groupAlive: Bool { kill(-pid, 0) == 0 || errno == EPERM }

    private func wait(_ limit: Duration, until done: () -> Bool) async {
        let deadline = ContinuousClock.now + limit
        while !done(), ContinuousClock.now < deadline { polls.withLock { $0 += 1 }; try? await Task.sleep(for: .milliseconds(50)) }
    }
}

private func high(_ descriptor: Int32) -> Int32 {
    let moved = fcntl(descriptor, F_DUPFD_CLOEXEC, 10)
    close(descriptor)
    return moved
}
