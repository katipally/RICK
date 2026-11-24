import Darwin
import Foundation
import os
import RChat
import RHome
import RStore

public struct EngineError: Error, LocalizedError, Equatable {
    public let code: ErrorCode, message: String
    public init(_ code: ErrorCode, _ message: String) { self.code = code; self.message = message }
    public var errorDescription: String? { message }
}

/// Who is on the other end of an op. What a client says about itself is only a hint; the engine decides from the channel.
public enum Channel: Sendable, Equatable {
    /// Code inside Rick.app: the notch.
    case app
    /// Any process of this user that got through the peer check.
    case socket(pid: Int32)
}

/// What the server needs from the engine. `perform` answers every op except `subscribe`, which streams.
public protocol EngineBackend: Sendable {
    func info() async -> EngineInfo
    func subscribe(task: TaskID?, since: UInt64) async throws -> EventSubscription
    func perform(_ op: Op) async throws -> Payload
    func perform(_ op: Op, via channel: Channel) async throws -> Payload
    /// The connection that started these tool calls and waited on them has gone.
    func abandon(_ tasks: [TaskID]) async
}

extension EngineBackend {
    /// For a backend that does not tell channels apart.
    public func perform(_ op: Op, via channel: Channel) async throws -> Payload { try await perform(op) }
    public func abandon(_ tasks: [TaskID]) async {}
}

/// What the server needs from the app for the keeper's calls. The keeper's pushes go the other way, through `EngineServer.pushToKeeper`.
public protocol KeeperEndpoint: Sendable {
    /// Calls arrive one at a time, in the order the keeper made them.
    func keeperCall(_ call: KeeperCall) async throws -> KeeperReply
    /// The reply to `call` is on the wire. Whatever must not overtake that reply, such as the pushes an attach resends, goes here.
    func keeperAnswered(_ call: KeeperCall) async
    /// The connection the last `keeperCall` came over has gone, and no newer keeper connection replaced it.
    func keeperDropped() async
}

/// Where the socket is. `~/.rick/run/rick.sock` unless that path cannot fit in `sun_path`, then `rick-<uid>.sock` in a per-user temp folder.
/// Either way the chosen path is written to `~/.rick/run/endpoint`, which is where clients look first.
public struct SocketLocation: Sendable, Equatable {
    public let path: String
    public let endpointFile: URL

    public static func resolve(home: RickHome, fallbackDirectory: URL = FileManager.default.temporaryDirectory) throws -> SocketLocation {
        var path = home.run.appendingPathComponent("rick.sock").path
        if path.utf8.count > Posix.maxPath { path = fallbackDirectory.appendingPathComponent("rick-\(getuid()).sock").path }
        guard path.utf8.count <= Posix.maxPath else { throw EngineError(.unavailable, "No socket path fits in \(Posix.maxPath) bytes. Set RICK_HOME to a shorter folder.") }
        return SocketLocation(path: path, endpointFile: home.run.appendingPathComponent("endpoint"))
    }

    /// What a client connects to: the server's recorded choice, else where the server would put it.
    public static func discover(home: RickHome, fallbackDirectory: URL = FileManager.default.temporaryDirectory) -> String {
        let recorded = (try? String(contentsOf: home.run.appendingPathComponent("endpoint"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let recorded, !recorded.isEmpty { return recorded }
        return (try? resolve(home: home, fallbackDirectory: fallbackDirectory).path) ?? home.run.appendingPathComponent("rick.sock").path
    }
}

/// Accepts clients on a Unix socket. Every peer passes `policy`, or `keeperPolicy` for the keeper, before any byte is read.
public final class EngineServer: @unchecked Sendable {
    public static let alreadyRunning = "Another Rick engine is already running."
    /// Each client costs two threads, so a runaway script that keeps connecting is refused instead of exhausting them.
    static let maxClients = 64
    private struct State { var listener: Int32 = -1, wake: Int32 = -1, running = false, connections: [ObjectIdentifier: Connection] = [:], keeper: Connection? }
    private let location: SocketLocation
    private let policy: PeerPolicy
    private let keeperPolicy: PeerPolicy?
    private let keeper: (any KeeperEndpoint)?
    private let backend: any EngineBackend
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Without `keeper` and `keeperPolicy` no keeper is admitted.
    public init(location: SocketLocation, policy: PeerPolicy, keeperPolicy: PeerPolicy? = nil, keeper: (any KeeperEndpoint)? = nil, backend: any EngineBackend) {
        self.location = location; self.policy = policy; self.keeperPolicy = keeperPolicy; self.keeper = keeper; self.backend = backend
    }

    /// Sends one push to the newest keeper connection. False when none is linked or the write failed, so the caller keeps it for the next attach.
    @discardableResult
    public func pushToKeeper(seq: UInt64, _ push: KeeperPush) -> Bool {
        guard let connection = state.withLock({ $0.keeper }), let line = try? KeeperFrame.kPush(seq: seq, push: push).line() else { return false }
        return connection.send(line)
    }

    /// Throws `.unavailable` when another engine already answers on the path. A socket file nobody answers on is stale and replaced.
    public func start() throws {
        let directory = URL(fileURLWithPath: location.path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: location.endpointFile.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try clearStaleNode()
        var addr = try Posix.address(location.path)
        let fd = try Posix.socket()
        var pipeEnds: [Int32] = [0, 0]
        guard pipe(&pipeEnds) == 0 else { Darwin.close(fd); throw SocketError.errno("pipe") }
        for end in pipeEnds { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        let previous = umask(0o177)
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        let bindError = errno
        umask(previous)
        guard bound == 0, listen(fd, 16) == 0 else {
            let problem = bound == 0 ? SocketError.errno("listen") : SocketError(message: "bind: \(String(cString: strerror(bindError)))")
            Darwin.close(fd); pipeEnds.forEach { Darwin.close($0) }; throw problem
        }
        do { try Data(location.path.utf8).write(to: location.endpointFile, options: .atomic) } catch {
            Darwin.close(fd); pipeEnds.forEach { Darwin.close($0) }; throw error
        }
        chmod(location.endpointFile.path, 0o600)
        let (readEnd, writeEnd) = (pipeEnds[0], pipeEnds[1])
        state.withLock { $0.listener = fd; $0.wake = writeEnd; $0.running = true }
        Thread.detachNewThread { [self] in acceptLoop(fd, wake: readEnd, wakeWriter: writeEnd) }
    }

    /// Disconnects every client and removes the socket, but only when it is still this server's node.
    public func stop() {
        let connections = state.withLock { s -> [Connection] in
            guard s.running else { return [] }
            s.running = false
            _ = write(s.wake, "x", 1)
            return Array(s.connections.values)
        }
        connections.forEach { $0.close() }
        unlink(location.path)
        try? FileManager.default.removeItem(at: location.endpointFile)
    }

    private func clearStaleNode() throws {
        var info = stat()
        guard lstat(location.path, &info) == 0 else { return }
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else { throw EngineError(.unavailable, "\(location.path) exists and is not Rick's socket.") }
        let (fd, failure) = try Posix.connect(location.path)
        if failure == nil { Darwin.close(fd); throw EngineError(.unavailable, Self.alreadyRunning) }
        guard failure == ECONNREFUSED else { throw SocketError(message: "connect: \(String(cString: strerror(failure!)))") }
        unlink(location.path)
    }

    /// Blocks in `poll` until a client arrives or `stop` writes to the wake pipe.
    private func acceptLoop(_ listener: Int32, wake: Int32, wakeWriter: Int32) {
        defer {
            state.withLock { if $0.wake == wakeWriter { $0.wake = -1 } }
            Darwin.close(wakeWriter); Darwin.close(wake); Darwin.close(listener)
        }
        while state.withLock({ $0.running }) {
            var ready = [pollfd(fd: listener, events: Int16(POLLIN), revents: 0), pollfd(fd: wake, events: Int16(POLLIN), revents: 0)]
            guard poll(&ready, 2, -1) > 0 else { continue }
            if ready[1].revents != 0 { return }
            guard ready[0].revents & Int16(POLLIN) != 0 else { continue }
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else {
                // The backlog stays readable while descriptors are exhausted, so without a pause this loop would spin.
                if errno == EMFILE || errno == ENFILE { usleep(100_000) }
                continue
            }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            let connection = Connection(fd: fd)
            if policy.allows(fd) { serve(connection, asKeeper: false) }
            else if keeper != nil, keeperPolicy?.allows(fd) == true { serve(connection, asKeeper: true) }
            else { connection.discard() }
        }
    }

    private func serve(_ connection: Connection, asKeeper: Bool) {
        let key = ObjectIdentifier(connection)
        let session = Session(connection: connection, backend: backend, channel: .socket(pid: connection.peerPID), keeper: asKeeper ? keeper : nil,
                              adopt: { [state] in state.withLock { s in let old = s.keeper; s.keeper = connection; return old } })
        guard state.withLock({ s in s.running && s.connections.count < Self.maxClients ? { s.connections[key] = connection; return true }() : false }) else { connection.discard(); return }
        connection.start(onLine: { session.receive($0) }, onClose: { [state, keeper] in
            session.closed()
            let wasKeeper = state.withLock { s in
                s.connections.removeValue(forKey: key)
                guard s.keeper === connection else { return false }
                s.keeper = nil
                return true
            }
            if wasKeeper, let keeper { Task { await keeper.keeperDropped() } }
        })
    }
}

/// One client's conversation. Requests run concurrently; each reply or stream frame carries the request's id.
private final class Session: @unchecked Sendable {
    private let connection: Connection
    private let backend: any EngineBackend
    private let channel: Channel
    /// Set for a keeper peer, which speaks only `KeeperFrame`. `adopt` makes this connection the keeper's and returns the one it replaced.
    private let keeper: (any KeeperEndpoint)?
    private let adopt: @Sendable () -> Connection?
    private let work = OSAllocatedUnfairLock(initialState: (greeted: false, over: false, tasks: [UUID: Task<Void, Never>](), abandonable: [TaskID](), tail: nil as Task<Void, Never>?))

    init(connection: Connection, backend: any EngineBackend, channel: Channel, keeper: (any KeeperEndpoint)? = nil, adopt: @escaping @Sendable () -> Connection? = { nil }) {
        self.connection = connection; self.backend = backend; self.channel = channel; self.keeper = keeper; self.adopt = adopt
    }

    func receive(_ line: Data) {
        if let frame = try? Frame.decode(line) {
            guard keeper == nil else { return reject(id: 0, "A keeper speaks only keeper frames.") }
            return receive(frame)
        }
        guard let frame = try? KeeperFrame.decode(line) else { return reject(id: 0, "That line is not a frame.") }
        guard let keeper else { return reject(id: 0, "Keeper frames are for the keeper.") }
        receive(frame, from: keeper)
    }

    private func receive(_ frame: KeeperFrame, from keeper: any KeeperEndpoint) {
        let greeted = work.withLock { $0.greeted }
        switch frame {
        case .kHello where !greeted:
            work.withLock { $0.greeted = true }
            adopt()?.close()
            send(.kAck)
        case .kCall(let id, let call) where greeted:
            serially { [self] in
                do {
                    send(.kReply(id: id, reply: try await keeper.keeperCall(call)))
                    await keeper.keeperAnswered(call)
                } catch { send(.kFail(id: id, message: error.localizedDescription)) }
            }
        default:
            reject(id: 0, "Expected hello first, then calls.")
        }
    }

    private func receive(_ frame: Frame) {
        let greeted = work.withLock { $0.greeted }
        switch frame {
        case .hello(let proto, _) where !greeted:
            guard proto == Wire.proto else { return reject(id: 0, "Engine speaks protocol \(Wire.proto), client sent \(proto).") }
            work.withLock { $0.greeted = true }
            run { [self] in send(.helloAck(proto: Wire.proto, info: await backend.info())) }
        case .request(let id, let op) where greeted:
            run { [self] in await handle(id, op) }
        default:
            reject(id: 0, "Expected hello first, then requests.")
        }
    }

    func closed() {
        let abandoned = work.withLock { state in
            state.over = true; state.tasks.values.forEach { $0.cancel() }
            return state.abandonable
        }
        if !abandoned.isEmpty { Task { [backend] in await backend.abandon(abandoned) } }
    }

    private func run(_ body: @escaping @Sendable () async -> Void) {
        let key = UUID()
        work.withLock { state in
            guard !state.over else { return }
            state.tasks[key] = Task { await body(); work.withLock { _ = $0.tasks.removeValue(forKey: key) } }
        }
    }

    /// The keeper's calls run one after another: an update must be taken before the next, and `done` after the send it finishes.
    private func serially(_ body: @escaping @Sendable () async -> Void) {
        let key = UUID()
        work.withLock { state in
            guard !state.over else { return }
            let previous = state.tail
            let next = Task { await previous?.value; await body(); work.withLock { _ = $0.tasks.removeValue(forKey: key) } }
            state.tail = next
            state.tasks[key] = next
        }
    }

    private func reject(id: Int, _ message: String) {
        send(.failure(id: id, code: .usage, message: message))
        connection.close()
    }

    @discardableResult
    private func send(_ frame: Frame) -> Bool { (try? frame.line()).map(connection.send) ?? false }

    @discardableResult
    private func send(_ frame: KeeperFrame) -> Bool { (try? frame.line()).map(connection.send) ?? false }

    private func handle(_ id: Int, _ op: Op) async {
        do {
            if case .subscribe(let task, let since) = op {
                let subscription = try await backend.subscribe(task: task, since: since)
                send(.ok(id: id, result: .subscribed(truncated: subscription.truncated)))
                for await envelope in subscription.events {
                    guard send(.event(id: id, envelope: envelope)) else { return }
                }
                if !Task.isCancelled { send(.end(id: id, reason: .overrun)) }
            } else {
                let result = try await backend.perform(op, via: channel)
                if case .toolCall(_, _, _, true) = op, case .task(let record) = result, work.withLock({ state in state.abandonable.append(record.id); return state.over }) {
                    await backend.abandon([record.id])
                }
                send(.ok(id: id, result: result))
            }
        } catch let error as EngineError {
            send(.failure(id: id, code: error.code, message: error.message))
        } catch {
            send(.failure(id: id, code: .internalError, message: error.localizedDescription))
        }
    }
}
