import Foundation
import RChat

struct ComputerCDPError: Error, LocalizedError, Equatable, Sendable {
    var message: String
    var errorDescription: String? { message }
}

/// The browser's command channel: JSON messages in both directions. The WebSocket link is the real one; a test supplies its own.
struct ComputerCDPLink: Sendable {
    var send: @Sendable (Data) async throws -> Void
    var incoming: AsyncStream<Data>
    var close: @Sendable () -> Void
}

/// Chrome DevTools Protocol over one link. Replies are matched to commands by id; each command has a timeout and ends with the task that sent it.
actor ComputerCDP {
    static let commandTimeout = Duration.seconds(30)

    private let link: ComputerCDPLink
    private var nextID = 0
    private var pending: [Int: CheckedContinuation<JSONValue, any Error>] = [:]
    private var timers: [Int: Task<Void, Never>] = [:]
    private var receiver: Task<Void, Never>?
    private(set) var isOpen = true

    init(_ link: ComputerCDPLink) { self.link = link }

    func send(_ method: String, _ params: [String: JSONValue] = [:], session: String? = nil, timeout: Duration = ComputerCDP.commandTimeout) async throws -> JSONValue {
        guard isOpen else { throw ComputerCDPError(message: "The browser is not running.") }
        // Reading starts with the first command so the reader never runs before the actor is fully formed.
        if receiver == nil { receiver = Task { [weak self] in await self?.receive() } }
        nextID += 1
        let id = nextID
        var message: [String: JSONValue] = ["id": .int(id), "method": .string(method), "params": .object(params)]
        if let session { message["sessionId"] = .string(session) }
        let data = try JSONEncoder().encode(JSONValue.object(message))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(throwing: CancellationError()) }
                pending[id] = continuation
                timers[id] = Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    await self?.finish(id, .failure(ComputerCDPError(message: "\(method) timed out.")))
                }
                Task { [link] in
                    do { try await link.send(data) }
                    catch { self.finish(id, .failure(ComputerCDPError(message: "The browser is not running."))) }
                }
            }
        } onCancel: {
            Task { await self.finish(id, .failure(CancellationError())) }
        }
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        link.close()
        receiver?.cancel()
        for id in Array(pending.keys) { finish(id, .failure(ComputerCDPError(message: "The browser was closed."))) }
    }

    private func finish(_ id: Int, _ result: Result<JSONValue, any Error>) {
        timers.removeValue(forKey: id)?.cancel()
        pending.removeValue(forKey: id)?.resume(with: result)
    }

    private func receive() async {
        for await data in link.incoming {
            guard let message = try? JSONDecoder().decode(JSONValue.self, from: data), let id = message["id"]?.integer else { continue }
            if let reason = message["error"]?["message"]?.string { finish(id, .failure(ComputerCDPError(message: reason))) }
            else { finish(id, .success(message["result"] ?? .null)) }
        }
        isOpen = false
        for id in Array(pending.keys) { finish(id, .failure(ComputerCDPError(message: "The browser was closed."))) }
    }
}

/// A browser's DevTools endpoint over a WebSocket. Only loopback is dialled: the browser Rick starts listens there and nowhere else.
enum ComputerWebSocket {
    /// A DOM snapshot of a large page is megabytes of JSON; the default frame limit is 1 MiB.
    static let maxMessageBytes = 64 * 1024 * 1024

    static func link(to url: URL) throws -> ComputerCDPLink {
        guard url.scheme == "ws", let host = url.host, ["127.0.0.1", "localhost", "::1"].contains(host) else {
            throw ComputerCDPError(message: "Only a loopback DevTools endpoint can be used.")
        }
        let session = URLSession(configuration: .ephemeral)
        let task = session.webSocketTask(with: url)
        task.maximumMessageSize = maxMessageBytes
        let incoming = AsyncStream<Data> { continuation in
            let reader = Task {
                while !Task.isCancelled {
                    guard let message = try? await task.receive() else { break }
                    switch message {
                    case .data(let data): continuation.yield(data)
                    case .string(let text): continuation.yield(Data(text.utf8))
                    @unknown default: break
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in reader.cancel() }
        }
        task.resume()
        return ComputerCDPLink(send: { try await task.send(.string(String(decoding: $0, as: UTF8.self))) }, incoming: incoming,
                               close: { task.cancel(with: .goingAway, reason: nil); session.invalidateAndCancel() })
    }
}

/// `DevToolsActivePort` is two lines: the port the browser picked, then the path of its browser endpoint.
enum DevToolsEndpoint {
    static func parse(_ text: String) -> URL? {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.count >= 2, let port = Int(lines[0]), (1...65535).contains(port), lines[1].hasPrefix("/devtools/browser/") else { return nil }
        return URL(string: "ws://127.0.0.1:\(port)\(lines[1])")
    }
}
