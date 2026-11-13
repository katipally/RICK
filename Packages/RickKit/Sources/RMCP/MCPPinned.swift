import CFNetwork
import Darwin
import Foundation
import Network
import RChat
import os

/// One HTTP/1.1 exchange over a socket opened to an address vetted here. The name is resolved once, every address must be public,
/// and TLS still checks the certificate against the original host name, so a name that answers differently a second time is never reached.
/// URLSession has no hook between resolving and connecting, which is why this speaks HTTP itself. Redirects are not followed.
enum MCPPinned {
    struct Reply { let status: Int; let body: Data }

    private static let limit = 1_048_576

    /// A system proxy picks the address itself, so those requests stay on URLSession.
    static var proxied: Bool {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else { return false }
        return ["HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable"].contains { (settings[$0] as? NSNumber)?.intValue == 1 }
    }

    static func fetch(_ request: URLRequest) async throws -> Reply {
        guard let url = request.url, let host = url.host, let port = NWEndpoint.Port(rawValue: UInt16(url.port ?? (url.scheme == "https" ? 443 : 80))) else {
            throw ChatError.invalidRequest("Invalid sign-in address.")
        }
        let found = await addresses(of: host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")))
        guard !found.isEmpty, !found.contains(where: MCPOAuth.isPrivate(address:)) else {
            throw ChatError.invalidRequest("Rick will not contact a private or local address during sign-in.")
        }
        let bytes = try head(of: request, url: url, host: host)
        return try await withThrowingTaskGroup(of: Reply.self) { group in
            group.addTask { try await exchange(bytes, to: found, port: port, host: host, tls: url.scheme == "https") }
            group.addTask { try await Task.sleep(for: .seconds(30)); throw URLError(.timedOut) }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    /// Numeric addresses, v4 and v6, in the order the system prefers them.
    static func addresses(of host: String) async -> [String] {
        await Task.detached {
            var hints = addrinfo(); hints.ai_socktype = SOCK_STREAM
            var list: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return [] }
            defer { freeaddrinfo(first) }
            var result: [String] = []
            var node: UnsafeMutablePointer<addrinfo>? = first
            while let entry = node?.pointee {
                var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                if let address = entry.ai_addr {
                    let family = entry.ai_family
                    let ok: Bool = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { v4 in
                        family == AF_INET && inet_ntop(AF_INET, &v4.pointee.sin_addr, &text, socklen_t(text.count)) != nil
                    } || address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { v6 in
                        family == AF_INET6 && inet_ntop(AF_INET6, &v6.pointee.sin6_addr, &text, socklen_t(text.count)) != nil
                    }
                    let literal = String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    if ok, !result.contains(literal) { result.append(literal) }
                }
                node = entry.ai_next
            }
            return result
        }.value
    }

    private static func head(of request: URLRequest, url: URL, host: String) throws -> Data {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.scheme = nil; parts?.host = nil; parts?.port = nil
        let target = (parts?.string).flatMap { $0.isEmpty ? nil : $0 } ?? "/"
        let defaultPort = url.scheme == "https" ? 443 : 80
        var lines = ["\(request.httpMethod ?? "GET") \(target) HTTP/1.1", "Host: \(host.contains(":") ? "[\(host)]" : host)\(url.port.flatMap { $0 == defaultPort ? nil : ":\($0)" } ?? "")",
                     "Connection: close", "Accept-Encoding: identity"]
        for (name, value) in request.allHTTPHeaderFields ?? [:] {
            guard !value.contains("\r"), !value.contains("\n") else { throw ChatError.invalidRequest("A sign-in header contains a newline.") }
            lines.append("\(name): \(value)")
        }
        let body = request.httpBody ?? Data()
        if !body.isEmpty || request.httpMethod == "POST" { lines.append("Content-Length: \(body.count)") }
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + body
    }

    private final class Once: Sendable {
        private let done = OSAllocatedUnfairLock(initialState: false)
        func first() -> Bool { done.withLock { let was = $0; $0 = true; return !was } }
    }

    private static func connect(_ address: String, port: NWEndpoint.Port, host: String, tls: Bool) async throws -> NWConnection {
        let options = NWProtocolTLS.Options()
        sec_protocol_options_set_tls_server_name(options.securityProtocolOptions, host)
        let connection = NWConnection(to: .hostPort(host: NWEndpoint.Host(address), port: port), using: NWParameters(tls: tls ? options : nil))
        let once = Once()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: if once.first() { continuation.resume() }
                    case .failed(let error), .waiting(let error): if once.first() { continuation.resume(throwing: error); connection.cancel() }
                    case .cancelled: if once.first() { continuation.resume(throwing: CancellationError()) }
                    default: break
                    }
                }
                connection.start(queue: .global())
                if Task.isCancelled { connection.cancel() }
            }
        } onCancel: { connection.cancel() }
        return connection
    }

    static func exchange(_ request: Data, to addresses: [String], port: NWEndpoint.Port, host: String, tls: Bool) async throws -> Reply {
        var failure: Error = URLError(.cannotConnectToHost)
        var live: NWConnection?
        for address in addresses {
            do { live = try await connect(address, port: port, host: host, tls: tls); break } catch { failure = error }
        }
        guard let connection = live else { throw failure }
        defer { connection.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.send(content: request, completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                })
            }
            var received = Data()
            while true {
                let (chunk, complete) = try await receive(connection)
                if let chunk { received.append(chunk) }
                guard received.count <= limit else { throw ChatError.invalidRequest("A sign-in response was too large.") }
                if complete || framed(received) { break }
            }
            return try parse(received)
        } onCancel: { connection.cancel() }
    }

    private static func receive(_ connection: NWConnection) async throws -> (Data?, Bool) {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, complete, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: (data, complete)) }
            }
        }
    }

    /// Whether the reply states its own length and has all of it, so a server that ignores `Connection: close` does not hold the exchange open.
    private static func framed(_ raw: Data) -> Bool {
        guard let end = raw.range(of: Data("\r\n\r\n".utf8)) else { return false }
        let head = String(decoding: raw[..<end.lowerBound], as: UTF8.self).lowercased()
        if head.contains("\r\ntransfer-encoding:") { return head.contains("chunked") && (try? dechunk(Data(raw[end.upperBound...]))) != nil }
        guard let line = head.components(separatedBy: "\r\n").first(where: { $0.hasPrefix("content-length:") }), let length = Int(line.dropFirst(15).trimmingCharacters(in: .whitespaces)) else { return false }
        return raw.count - end.upperBound >= length
    }

    static func parse(_ raw: Data) throws -> Reply {
        let split = Data("\r\n\r\n".utf8)
        guard let end = raw.range(of: split) else { throw URLError(.badServerResponse) }
        let lines = String(decoding: raw[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let status = lines.first?.split(separator: " ").dropFirst().first.flatMap { Int($0) }
        guard let status else { throw URLError(.badServerResponse) }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() { if let colon = line.firstIndex(of: ":") { headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces) } }
        if let encoding = headers["content-encoding"], encoding.lowercased() != "identity" { throw URLError(.cannotDecodeContentData) }
        let body = raw[end.upperBound...]
        if let length = headers["content-length"].flatMap({ Int($0) }), headers["transfer-encoding"] == nil, body.count < length { throw URLError(.networkConnectionLost) }
        return Reply(status: status, body: headers["transfer-encoding"]?.lowercased().contains("chunked") == true ? try dechunk(Data(body)) : Data(body))
    }

    private static func dechunk(_ data: Data) throws -> Data {
        var out = Data(), rest = data[...]
        let crlf = Data("\r\n".utf8)
        while let line = rest.range(of: crlf) {
            let size = String(decoding: rest[..<line.lowerBound], as: UTF8.self).split(separator: ";").first.flatMap { Int($0.trimmingCharacters(in: .whitespaces), radix: 16) }
            guard let size, size >= 0 else { throw URLError(.cannotParseResponse) }
            if size == 0 { return out }
            let start = line.upperBound
            guard rest.count - (start - rest.startIndex) >= size else { throw URLError(.cannotParseResponse) }
            out.append(rest[start..<(start + size)])
            rest = rest[min(start + size + 2, rest.endIndex)...]
        }
        throw URLError(.cannotParseResponse)
    }
}
