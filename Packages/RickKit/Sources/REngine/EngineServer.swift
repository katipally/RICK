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

/// Accepts clients on a Unix socket. Every peer passes `policy` before any byte is read.
public final class EngineServer: @unchecked Sendable {
    public static let alreadyRunning = "Another Rick engine is already running."
    /// Each client costs two threads, so a runaway script that keeps connecting is refused instead of exhausting them.
    static let maxClients = 64
    private struct State { var listener: Int32 = -1, running = false, connections: [ObjectIdentifier: Connection] = [:] }
    private let location: SocketLocation
    private let policy: PeerPolicy
    private let backend: any EngineBackend
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init(location: SocketLocation, policy: PeerPolicy, backend: any EngineBackend) {
        self.location = location; self.policy = policy; self.backend = backend
    }

    /// Throws `.unavailable` when another engine already answers on the path. A socket file nobody answers on is stale and replaced.
    public func start() throws {
        let directory = URL(fileURLWithPath: location.path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: location.endpointFile.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try clearStaleNode()
        var addr = try Posix.address(location.path)
        let fd = try Posix.socket()
        let previous = umask(0o177)
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        let bindError = errno
        umask(previous)
        guard bound == 0, listen(fd, 16) == 0 else {
            let problem = bound == 0 ? SocketError.errno("listen") : SocketError(message: "bind: \(String(cString: strerror(bindError)))")
            Darwin.close(fd); throw problem
        }
        try Data(location.path.utf8).write(to: location.endpointFile, options: .atomic)
        chmod(location.endpointFile.path, 0o600)
        state.withLock { $0.listener = fd; $0.running = true }
        Thread.detachNewThread { [self] in acceptLoop(fd) }
    }

    /// Disconnects every client and removes the socket, but only when it is still this server's node.
    public func stop() {
        let connections = state.withLock { s -> [Connection] in
            guard s.running else { return [] }
            s.running = false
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

    private func acceptLoop(_ listener: Int32) {
        defer { Darwin.close(listener) }
        while state.withLock({ $0.running }) {
            var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 200) > 0 else { continue }
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { continue }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            let connection = Connection(fd: fd)
            guard policy.allows(fd) else { connection.discard(); continue }
            serve(connection)
        }
    }

    private func serve(_ connection: Connection) {
        let key = ObjectIdentifier(connection)
        let session = Session(connection: connection, backend: backend, channel: .socket(pid: connection.peerPID))
        guard state.withLock({ s in s.running && s.connections.count < Self.maxClients ? { s.connections[key] = connection; return true }() : false }) else { connection.discard(); return }
        connection.start(onLine: { session.receive($0) }, onClose: { [state] in
            session.closed()
            state.withLock { _ = $0.connections.removeValue(forKey: key) }
        })
    }
}

/// One client's conversation. Requests run concurrently; each reply or stream frame carries the request's id.
private final class Session: @unchecked Sendable {
    private let connection: Connection
    private let backend: any EngineBackend
    private let channel: Channel
    private let work = OSAllocatedUnfairLock(initialState: (greeted: false, over: false, tasks: [UUID: Task<Void, Never>](), abandonable: [TaskID]()))

    init(connection: Connection, backend: any EngineBackend, channel: Channel) { self.connection = connection; self.backend = backend; self.channel = channel }

    func receive(_ line: Data) {
        guard let frame = try? Frame.decode(line) else { return reject(id: 0, "That line is not a frame.") }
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

    private func reject(id: Int, _ message: String) {
        send(.failure(id: id, code: .usage, message: message))
        connection.close()
    }

    @discardableResult
    private func send(_ frame: Frame) -> Bool { (try? frame.line()).map(connection.send) ?? false }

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
