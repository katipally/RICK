import Foundation

public enum KeeperClientError: Error, LocalizedError, Equatable {
    case disconnected, timedOut
    /// The app answered the call with `kFail`.
    case refused(String)
    public var errorDescription: String? {
        switch self {
        case .disconnected: "Rick is not connected."
        case .timedOut: "Rick did not answer in time."
        case .refused(let message): message
        }
    }
}

/// The keeper's end of the socket. It connects, greets, and reconnects with a growing wait for as long as it runs.
/// `onLink(true)` fires after each greeting; start the `attach` call from a new task, never inline, because the callback runs on the line reader.
public actor KeeperClient {
    private struct Pending { let continuation: CheckedContinuation<KeeperReply, Error>, timer: Task<Void, Never> }
    private static let greetingTimeout = Duration.seconds(5)
    /// A link that drops sooner than this after its greeting does not reset the reconnect wait, so a peer that greets and hangs up is not redialed every second.
    private static let stableLink = Duration.seconds(10)

    private let path: String
    private let onPush: @Sendable (UInt64, KeeperPush) -> Void
    private let onLink: @Sendable (Bool) -> Void
    private var connection: Connection?
    private var linked = false
    private var nextID: UInt64 = 1
    private var pending: [UInt64: Pending] = [:]
    private var loop: Task<Void, Never>?

    /// `onPush` gets the app's pushes in order, one at a time.
    public init(path: String, onPush: @escaping @Sendable (UInt64, KeeperPush) -> Void, onLink: @escaping @Sendable (Bool) -> Void = { _ in }) {
        self.path = path; self.onPush = onPush; self.onLink = onLink
    }

    public var isLinked: Bool { linked }

    public func start() {
        guard loop == nil else { return }
        loop = Task { await run() }
    }

    public func stop() {
        loop?.cancel(); loop = nil
        connection?.close()
    }

    public func call(_ call: KeeperCall, timeout: Duration = .seconds(30)) async throws -> KeeperReply {
        guard linked, let connection else { throw KeeperClientError.disconnected }
        return try await withCheckedThrowingContinuation { continuation in
            let id = nextID
            nextID += 1
            guard let line = try? KeeperFrame.kCall(id: id, call: call).line(), connection.send(line) else { return continuation.resume(throwing: KeeperClientError.disconnected) }
            let timer = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                if !Task.isCancelled { await self?.finish(id, .failure(KeeperClientError.timedOut)) }
            }
            pending[id] = Pending(continuation: continuation, timer: timer)
        }
    }

    /// Tells the app push `seq` is finished. False when the app could not be told, so it resends after the next attach.
    @discardableResult
    public func done(seq: UInt64, messageID: Int? = nil, error: String? = nil) async -> Bool {
        (try? await call(.done(seq: seq, messageID: messageID, error: error))) != nil
    }

    private func run() async {
        var wait = 1
        while !Task.isCancelled {
            if await connectOnce() { wait = 1 }
            guard !Task.isCancelled else { return }
            try? await Task.sleep(for: .seconds(wait))
            wait = min(wait * 2, 30)
        }
    }

    /// True when the app greeted back and the link then lasted `stableLink`.
    private func connectOnce() async -> Bool {
        guard let (fd, failure) = try? Posix.connect(path), failure == nil else { return false }
        let connection = Connection(fd: fd)
        let (lines, continuation) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .unbounded)
        connection.start(onLine: { continuation.yield($0) }, onClose: { continuation.finish() })
        self.connection = connection
        guard let hello = try? KeeperFrame.kHello.line(), connection.send(hello) else { connection.close(); return false }
        let watchdog = Task { [weak self] in
            try? await Task.sleep(for: Self.greetingTimeout)
            if await self?.linked == false { connection.close() }
        }
        var greeted = false
        var linkedAt = ContinuousClock.now
        for await line in lines {
            guard let frame = try? KeeperFrame.decode(line) else { continue }
            switch frame {
            case .kAck where !greeted:
                greeted = true; linked = true; linkedAt = .now
                onLink(true)
            case .kReply(let id, let reply): finish(id, .success(reply))
            case .kFail(let id, let message): finish(id, .failure(KeeperClientError.refused(message)))
            case .kPush(let seq, let push): if greeted { onPush(seq, push) }
            case .kHello, .kAck, .kCall: break
            }
        }
        watchdog.cancel()
        connection.close()
        // A stop followed by a start may already have put a newer connection in place; its state is not ours to clear.
        if self.connection === connection {
            self.connection = nil
            if greeted { linked = false; onLink(false) }
            let dropped = pending
            pending = [:]
            for entry in dropped.values { entry.timer.cancel(); entry.continuation.resume(throwing: KeeperClientError.disconnected) }
        }
        return greeted && ContinuousClock.now - linkedAt >= Self.stableLink
    }

    private func finish(_ id: UInt64, _ result: Result<KeeperReply, Error>) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        entry.timer.cancel()
        entry.continuation.resume(with: result)
    }
}
