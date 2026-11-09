import Foundation
import Network
import os
import RChat
import RHome

/// A TCP relay from this Mac's loopback to one VM's cua-spacesd port. `MCPConnection` accepts plain HTTP only on loopback, and a task VM's address is not loopback;
/// the relay makes the VM's `/mcp` endpoint look like a local one without loosening that rule for any other server.
/// Open connections are capped, so a stuck client cannot grow it without bound.
final class LoopbackRelay: Sendable {
    /// Client connections; each one also holds a leg to the guest.
    static let maxConnections = 16
    private static let readyLimit: TimeInterval = 5
    private struct Open { var connections: [ObjectIdentifier: NWConnection] = [:]; var stopped = false }
    private let listener: NWListener
    private let host: NWEndpoint.Host
    private let guest: NWEndpoint.Port
    private let open = OSAllocatedUnfairLock(initialState: Open())
    private let queue = DispatchQueue(label: "com.rick.sandbox.relay")

    private init(host: String, guestPort: NWEndpoint.Port) throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters)
        self.host = NWEndpoint.Host(host); guest = guestPort
    }

    /// The loopback port the relay listens on.
    var port: UInt16 { listener.port?.rawValue ?? 0 }

    /// Listens on an ephemeral loopback port and forwards each connection to `host:guestPort`. Throws if the listener cannot become ready.
    static func start(to host: String, guestPort: UInt16) async throws -> LoopbackRelay {
        guard let guest = NWEndpoint.Port(rawValue: guestPort) else { throw SandboxError.guestUnreachable("Bad guest port.") }
        let relay = try LoopbackRelay(host: host, guestPort: guest)
        try await relay.listen()
        return relay
    }

    private func listen() async throws {
        let _: Void = try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let first: @Sendable () -> Bool = { resumed.withLock { let first = !$0; $0 = true; return first } }
            listener.newConnectionHandler = { [self] inbound in forward(inbound) }
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: if first() { continuation.resume() }
                case .failed(let error):
                    if first() { continuation.resume(throwing: error) } else { RickLog.error("Sandbox relay failed: \(error.localizedDescription)"); self?.stop() }
                case .cancelled: if first() { continuation.resume(throwing: SandboxError.guestUnreachable("The relay was stopped before it was ready.")) }
                default: break
                }
            }
            listener.start(queue: queue)
            // A listener that stays in `.waiting` never reports failure, so readiness has a deadline.
            queue.asyncAfter(deadline: .now() + Self.readyLimit) { [weak self] in
                guard first() else { return }
                continuation.resume(throwing: SandboxError.guestUnreachable("The relay did not become ready."))
                self?.stop()
            }
        }
    }

    private func forward(_ inbound: NWConnection) {
        let outbound = NWConnection(host: host, port: guest, using: .tcp)
        let admitted = open.withLock { state in
            guard !state.stopped, state.connections.count < 2 * Self.maxConnections else { return false }
            for connection in [inbound, outbound] { state.connections[ObjectIdentifier(connection)] = connection }
            return true
        }
        guard admitted else { inbound.cancel(); return }
        for connection in [inbound, outbound] { watch(connection) }
        Self.pump(inbound, outbound)
        Self.pump(outbound, inbound)
        inbound.start(queue: queue)
        outbound.start(queue: queue)
    }

    private func watch(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: _ = self?.open.withLock { $0.connections.removeValue(forKey: key) }
            default: break
            }
        }
    }

    /// Copies bytes one way until either side ends; ending cancels both, which is what closes the other direction.
    private static func pump(_ source: NWConnection, _ sink: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, finished, error in
            let end: @Sendable () -> Void = { source.cancel(); sink.cancel() }
            guard error == nil else { return end() }
            guard let data, !data.isEmpty else { return finished ? end() : pump(source, sink) }
            sink.send(content: data, completion: .contentProcessed { failure in
                if failure != nil || finished { end() } else { pump(source, sink) }
            })
        }
    }

    func stop() {
        listener.cancel()
        open.withLock { state in state.stopped = true; state.connections.values.forEach { $0.cancel() }; state.connections.removeAll() }
    }
}

/// One call to a VM's cua-spacesd `/mcp` endpoint (libs/cua-spacesd/crates/cua-spacesd-server/src/http/mcp.rs), outside `MCPConnection`:
/// that connection caps a reply at 1 MB, which a desktop screenshot passes. Each call opens its own MCP session and ends it, so the driver's cursor overlay goes with it.
struct GuestEndpoint: Sendable {
    let url: URL
    let token: String
    private static let session: URLSession = {
        let settings = URLSessionConfiguration.ephemeral
        settings.connectionProxyDictionary = [:]; settings.waitsForConnectivity = false; settings.urlCache = nil
        settings.timeoutIntervalForResource = 120
        return URLSession(configuration: settings)
    }()

    /// `GET /health` answers 204 without authentication while the daemon serves.
    func isServing() async -> Bool {
        var request = URLRequest(url: url.deletingLastPathComponent().appending(path: "health"), timeoutInterval: 3)
        request.httpMethod = "GET"
        return (try? await Self.session.data(for: request)).flatMap { ($0.1 as? HTTPURLResponse)?.statusCode } == 204
    }

    func call(_ tool: String, _ arguments: JSONValue, timeout: TimeInterval = 60) async throws -> JSONValue {
        let initialized = try await post(.object(["jsonrpc": .string("2.0"), "id": .number(1), "method": .string("initialize"),
            "params": .object(["protocolVersion": .string("2025-06-18"), "capabilities": .object([:]), "clientInfo": .object(["name": .string("Rick"), "version": .string("0.3.0")])])]), session: nil, timeout: timeout)
        guard let id = initialized.session else { throw SandboxError.guestUnreachable("The daemon opened no session.") }
        defer { Task { await self.close(id) } }
        _ = try await post(.object(["jsonrpc": .string("2.0"), "method": .string("notifications/initialized")]), session: id, timeout: timeout)
        let reply = try await post(.object(["jsonrpc": .string("2.0"), "id": .number(2), "method": .string("tools/call"),
            "params": .object(["name": .string(tool), "arguments": arguments])]), session: id, timeout: timeout).body
        if let error = reply["error"] { throw SandboxError.lume(error["message"]?.string ?? "The guest refused the call.") }
        guard let result = reply["result"] else { throw SandboxError.guestUnreachable("The daemon sent no result.") }
        return result
    }

    private func post(_ message: JSONValue, session: String?, timeout: TimeInterval) async throws -> (body: JSONValue, session: String?) {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(message)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let session { request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id") }
        let (data, response): (Data, URLResponse)
        do { (data, response) = try await Self.session.data(for: request) }
        catch let error as URLError { throw error.code == .cancelled ? CancellationError() : SandboxError.guestUnreachable(error.localizedDescription) }
        guard let http = response as? HTTPURLResponse else { throw SandboxError.guestUnreachable("Invalid reply.") }
        guard http.statusCode != 401 else { throw SandboxError.guestUnreachable("The daemon refused the token.") }
        guard http.statusCode < 300 else { throw SandboxError.guestUnreachable("The daemon answered \(http.statusCode).") }
        return (data.isEmpty ? .null : (try JSONDecoder().decode(JSONValue.self, from: data)), http.value(forHTTPHeaderField: "Mcp-Session-Id"))
    }

    private func close(_ session: String) async {
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = "DELETE"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id")
        _ = try? await Self.session.data(for: request)
    }
}
