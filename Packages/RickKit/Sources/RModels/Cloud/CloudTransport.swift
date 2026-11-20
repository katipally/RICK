import Foundation
import RChat
import RHome
import os

/// The turn's clock as it was when the session was built, since the session runs the executor outside the turn's task-local scope.
final class TurnClockRef: Hashable, Sendable {
    let clock: TurnClock?
    init(_ clock: TurnClock? = TurnClock.current) { self.clock = clock }
    static func == (a: TurnClockRef, b: TurnClockRef) -> Bool { a === b }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

/// One provider's connection: the session that carries requests and the only place its key is read.
final class CloudTransport: Hashable, Sendable {
    /// How long a request may stay silent before its first line. Once lines flow, only the turn's stall limit applies.
    static let firstLineTimeout = Duration.seconds(25)
    /// For a wire that sends nothing before its first chunk, at its quickest setting: a long prefill can outlast `firstLineTimeout` without the request being stuck.
    static let silentFirstLineTimeout = Duration.seconds(60)
    static let retryDelay = Duration.milliseconds(400)
    /// A provider asking for longer than this is left to the turn's own retry and fallback.
    static let longestRetryWait = Duration.seconds(5)

    let session: URLSession
    /// Nil for a server that may need longer to load a model before it answers.
    let firstLineTimeout: Duration?
    /// Checks consent and reads the Keychain at the moment of the request, so a withdrawn consent or a replaced key applies at once.
    let apiKey: @Sendable () throws -> String

    init(session: URLSession = .shared, firstLineTimeout: Duration? = CloudTransport.firstLineTimeout, apiKey: @escaping @Sendable () throws -> String) { self.session = session; self.firstLineTimeout = firstLineTimeout; self.apiKey = apiKey }
    static func == (a: CloudTransport, b: CloudTransport) -> Bool { a === b }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

    /// Posts `request` and calls `handle` with the JSON of every `data:` line of the reply, a keep-alive ping included, so the caller
    /// each line is progress for `clock`, which the turn's stall watchdog reads. Memory is one line at a time, so a reply of any length streams.
    /// A request that fails before `handle` has seen anything but an error event (no connection, no first line in time, 429 or a 5xx) is sent once more, so nothing is shown twice.
    func stream(_ request: URLRequest, key: String, clock: TurnClockRef = TurnClockRef(nil), handle: ([String: Any]) async throws -> Void) async throws {
        // The default 60 seconds would fail a slow model load or a long prefill before the turn's own stall watchdog gives up.
        var request = request
        request.timeoutInterval = TimeInterval(ModelRouter.cloudModelStall.components.seconds)
        var delivered = false
        do { try await once(request, key: key, clock: clock) { event in if event["error"] == nil && event["type"] as? String != "error" { delivered = true }; try await handle(event) } }
        catch where !delivered && !Task.isCancelled {
            guard let wait = Self.retryWait(after: error) else { throw error }
            try await Task.sleep(for: wait)
            try await once(request, key: key, clock: clock, handle: handle)
        }
    }

    /// Spreads simultaneous retries so many clients do not hit a recovering provider together.
    private static func jittered(_ base: Duration) -> Duration { base * Double.random(in: 0.5...1.5) }

    private static func retryWait(after error: Error) -> Duration? {
        switch error {
        case let http as HTTPFailure where http.status == 429 || (500...599).contains(http.status):
            let wait = http.retryAfter ?? jittered(retryDelay)
            return wait <= longestRetryWait ? wait : nil
        case let url as URLError where [.timedOut, .networkConnectionLost, .secureConnectionFailed, .cannotConnectToHost, .dnsLookupFailed].contains(url.code): return jittered(retryDelay)
        default: return nil
        }
    }

    /// Cancels the request's URLSession task when the first line is late, which `URLSession` cannot do by itself without also cutting off later gaps.
    private final class LateStart: NSObject, URLSessionTaskDelegate, Sendable {
        private let state = OSAllocatedUnfairLock<(task: URLSessionTask?, late: Bool)>(initialState: (nil, false))
        var late: Bool { state.withLock { $0.late } }
        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) { state.withLock { $0.task = task } }
        func expire() { state.withLock { $0.late = true; return $0.task }?.cancel() }
    }

    private func once(_ request: URLRequest, key: String, clock: TurnClockRef, handle: ([String: Any]) async throws -> Void) async throws {
        let start = LateStart()
        let timer = firstLineTimeout.map { limit in Task { if (try? await Task.sleep(for: limit)) != nil { start.expire() } } }
        defer { timer?.cancel() }
        do { try await read(request, key: key, clock: clock, delegate: start, firstLine: { timer?.cancel() }, handle: handle) }
        catch where start.late { throw URLError(.timedOut) }
    }

    private func read(_ request: URLRequest, key: String, clock: TurnClockRef, delegate: LateStart, firstLine: () -> Void, handle: ([String: Any]) async throws -> Void) async throws {
        let (bytes, response) = try await session.bytes(for: request, delegate: delegate)
        guard let http = response as? HTTPURLResponse else { throw HTTPFailure(status: 502, message: "The provider sent no HTTP answer.") }
        guard (200..<300).contains(http.statusCode) else {
            var body = Data()
            for try await byte in bytes { body.append(byte); if body.count >= 16_384 { break } }
            throw HTTPFailure(status: http.statusCode, retryAfter: HTTPFailure.retryAfter(in: http), message: Self.scrub(Self.message(in: body) ?? "", key: key), code: Self.code(in: body))
        }
        var lost = (count: 0, first: "")
        for try await line in SSELines(bytes) {
            firstLine()
            clock.clock?.touch()
            // Comments, `event:` and `id:` lines and blank lines carry no payload.
            guard line.hasPrefix("data:") else { continue }
            let body = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if body == "[DONE]" { try await handle(["done": true]); continue }
            if body.isEmpty { continue }
            guard let payload = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any] else {
                let shown = String(Self.scrub(body, key: key).prefix(200))
                if lost.count == 0 { lost.first = shown }
                lost.count += 1
                RickLog.error("A provider stream line was not a JSON object and was dropped: \(shown)")
                continue
            }
            try await handle(payload)
        }
        if lost.count > 0 { throw HTTPFailure(status: 502, message: "The provider stream held \(lost.count) unreadable data line\(lost.count == 1 ? "" : "s"), so part of the reply was lost. First: \(lost.first)") }
    }

    private static func code(in body: Data) -> String? {
        let error = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["error"] as? [String: Any]
        return error?["code"] as? String ?? error?["type"] as? String
    }

    private static func message(in body: Data) -> String? {
        let error = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["error"] as? [String: Any]
        return error?["message"] as? String ?? String(data: body, encoding: .utf8)
    }

    /// Removes the key itself (a shorter one would mangle ordinary words), anything shaped like a provider key or a bearer token, then bounds the length.
    static func scrub(_ text: String, key: String) -> String {
        var clean = key.count < 8 ? text : text.replacingOccurrences(of: key, with: "[key]")
        clean = clean.replacing(/sk-ant-[A-Za-z0-9_\-]{8,}|AIza[0-9A-Za-z_\-]{20,}|sk-[A-Za-z0-9_\-]{20,}|Bearer\s+[A-Za-z0-9._~+\/=\-]{8,}/, with: "[key]")
        return String(clean.prefix(400))
    }

    /// An error event inside a 200 stream, as the status it would have had outside one.
    static func failure(inStream error: [String: Any], key: String) -> HTTPFailure {
        let status = switch error["type"] as? String {
        case "overloaded_error": 529
        case "rate_limit_error": 429
        case "authentication_error": 401
        case "permission_error": 403
        case "request_too_large": 413
        case "invalid_request_error": 400
        default: 500
        }
        return HTTPFailure(status: status, message: scrub(error["message"] as? String ?? "", key: key), code: error["code"] as? String ?? error["type"] as? String)
    }
}

/// Splits a byte stream into lines on `\n` (a trailing `\r` is dropped). Decoding happens per complete line, so a multi-byte character split across chunks is safe.
/// One pass over the bytes, memory bounded by `maxLine`: a longer line throws instead of growing without limit.
struct LineSplitter {
    /// Far above any real event (an inline image result is a few MiB) and still a hard bound on a misbehaving server.
    static let maxLine = 8 * 1024 * 1024
    private var pending = Data()
    let limit: Int
    init(limit: Int = LineSplitter.maxLine) { self.limit = limit }

    mutating func push(_ byte: UInt8) throws -> String? {
        if byte == 0x0A { return take() }
        guard pending.count < limit else { throw HTTPFailure(status: 502, message: "The provider sent a line longer than \(limit) bytes.") }
        pending.append(byte)
        return nil
    }

    /// The unterminated last line, if any.
    mutating func finish() -> String? { pending.isEmpty ? nil : take() }

    private mutating func take() -> String {
        if pending.last == 0x0D { pending.removeLast() }
        defer { pending.removeAll(keepingCapacity: true) }
        return String(decoding: pending, as: UTF8.self)
    }
}

struct SSELines<Bytes: AsyncSequence>: AsyncSequence where Bytes.Element == UInt8 {
    typealias Element = String
    let bytes: Bytes
    let limit: Int
    init(_ bytes: Bytes, limit: Int = LineSplitter.maxLine) { self.bytes = bytes; self.limit = limit }

    struct Iterator: AsyncIteratorProtocol {
        var source: Bytes.AsyncIterator
        var splitter: LineSplitter
        var done = false
        mutating func next() async throws -> String? {
            while !done {
                guard let byte = try await source.next() else { done = true; break }
                if let line = try splitter.push(byte) { return line }
            }
            return splitter.finish()
        }
    }
    func makeAsyncIterator() -> Iterator { Iterator(source: bytes.makeAsyncIterator(), splitter: LineSplitter(limit: limit)) }
}
