import Foundation
import os
import RChat

public enum ClientError: Error, LocalizedError, Equatable {
    /// Nothing answers at the path: no engine, or a stale socket file.
    case unreachable(String)
    case disconnected
    /// The stream fell too far behind and stopped. Subscribe again with the last `seq` seen.
    case overrun
    public var errorDescription: String? {
        switch self {
        case .unreachable(let why): why
        case .disconnected: "The engine closed the connection."
        case .overrun: "The stream fell behind and was cut off."
        }
    }
}

public struct EventStream: Sendable {
    public let truncated: Bool
    public let events: AsyncThrowingStream<EventEnvelope, Error>
}

/// One connection to the engine. Safe to use from several tasks.
public final class EngineClient: Sendable {
    private struct State {
        var next = 1, over = false
        var calls: [Int: CheckedContinuation<Payload, Error>] = [:]
        var streams: [Int: AsyncThrowingStream<EventEnvelope, Error>.Continuation] = [:]
        var greeting: CheckedContinuation<EngineInfo, Error>?
    }
    private let connection: Connection
    private let state: OSAllocatedUnfairLock<State>
    public let info: EngineInfo

    /// Connects and greets. Throws `.unreachable` when nothing listens, and `.disconnected` when the engine refuses this program.
    public static func connect(path: String, name: String, greetingTimeout: Duration = .seconds(5)) async throws -> EngineClient {
        let (fd, failure): (Int32, Int32?)
        do { (fd, failure) = try Posix.connect(path) } catch let error as SocketError { throw ClientError.unreachable(error.message) }
        if let failure { throw ClientError.unreachable(failure == ENOENT ? "No engine socket at \(path)." : "Cannot reach the engine at \(path): \(String(cString: strerror(failure))).") }
        let connection = Connection(fd: fd)
        let state = OSAllocatedUnfairLock(initialState: State())
        let info: EngineInfo = try await withCheckedThrowingContinuation { greeting in
            state.withLock { $0.greeting = greeting }
            connection.start(onLine: { line in Self.receive(line, state) }, onClose: { Self.fail(state, ClientError.disconnected) })
            connection.send((try? Frame.hello(proto: Wire.proto, client: name).line()) ?? Data())
            Task {
                try? await Task.sleep(for: greetingTimeout)
                let timedOut = state.withLock { s in s.greeting.take()?.resume(throwing: ClientError.unreachable("The engine did not answer in time.")) != nil }
                if timedOut { connection.close() }
            }
        }
        return EngineClient(connection: connection, info: info, state: state)
    }

    private init(connection: Connection, info: EngineInfo, state: OSAllocatedUnfairLock<State>) { self.connection = connection; self.info = info; self.state = state }

    public func close() { connection.close() }

    public func request(_ op: Op) async throws -> Payload {
        try await withCheckedThrowingContinuation { call in
            let id = state.withLock { s -> Int? in
                guard !s.over else { return nil }
                defer { s.next += 1 }
                s.calls[s.next] = call
                return s.next
            }
            guard let id else { return call.resume(throwing: ClientError.disconnected) }
            send(id, op)
        }
    }

    /// Replays events with `seq > since`, then follows live. `task` nil follows every task.
    public func subscribe(task: TaskID?, since: UInt64) async throws -> EventStream {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: EventEnvelope.self, bufferingPolicy: .unbounded)
        let id = state.withLock { s -> Int? in
            guard !s.over else { return nil }
            defer { s.next += 1 }
            s.streams[s.next] = continuation
            return s.next
        }
        guard let id else { throw ClientError.disconnected }
        let result: Payload = try await withCheckedThrowingContinuation { call in
            state.withLock { $0.calls[id] = call }
            send(id, .subscribe(task: task, since: since))
        }
        guard case .subscribed(let truncated) = result else { throw EngineError(.internalError, "Unexpected reply to subscribe.") }
        continuation.onTermination = { [state] _ in state.withLock { _ = $0.streams.removeValue(forKey: id) } }
        return EventStream(truncated: truncated, events: stream)
    }

    private func send(_ id: Int, _ op: Op) {
        guard let line = try? Frame.request(id: id, op: op).line(), connection.send(line) else { return Self.fail(state, ClientError.disconnected) }
    }

    private static func receive(_ line: Data, _ state: OSAllocatedUnfairLock<State>) {
        guard let frame = try? Frame.decode(line) else { return }
        switch frame {
        case .helloAck(_, let info): state.withLock { $0.greeting.take()?.resume(returning: info) }
        case .ok(let id, let result): state.withLock { $0.calls.removeValue(forKey: id)?.resume(returning: result) }
        case .failure(let id, let code, let message):
            if id == 0 { fail(state, EngineError(code, message)) }
            else { state.withLock { $0.calls.removeValue(forKey: id)?.resume(throwing: EngineError(code, message)) } }
        case .event(let id, let envelope): state.withLock { _ = $0.streams[id]?.yield(envelope) }
        case .end(let id, let reason): state.withLock { $0.streams.removeValue(forKey: id)?.finish(throwing: reason == .overrun ? ClientError.overrun : ClientError.disconnected) }
        case .hello, .request: break
        }
    }

    private static func fail(_ state: OSAllocatedUnfairLock<State>, _ error: Error) {
        let (calls, streams, greeting) = state.withLock { s -> ([CheckedContinuation<Payload, Error>], [AsyncThrowingStream<EventEnvelope, Error>.Continuation], CheckedContinuation<EngineInfo, Error>?) in
            s.over = true
            defer { s.calls = [:]; s.streams = [:]; s.greeting = nil }
            return (Array(s.calls.values), Array(s.streams.values), s.greeting)
        }
        calls.forEach { $0.resume(throwing: error) }
        streams.forEach { $0.finish(throwing: error) }
        greeting?.resume(throwing: error)
    }
}

private extension Optional {
    mutating func take() -> Wrapped? { defer { self = nil }; return self }
}
