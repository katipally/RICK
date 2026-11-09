import Darwin
import Foundation

/// The network `FaviconStore` uses: https only, to public hosts only, with no cookies, no cache, no credentials and no referrer. A name that resolves to a private
/// address is refused, so a public-looking name cannot point Rick at the local network, and a redirect is followed only to a host that passes the same checks.
public final class SiteNetwork: NSObject, FaviconNetwork, URLSessionTaskDelegate, @unchecked Sendable {
    /// Most bytes read from one reply; an icon or the head of a page is far smaller.
    static let byteLimit = 512 * 1024

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 10
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    public override init() { super.init() }

    public func get(_ url: URL) async throws -> (data: Data, url: URL) {
        guard Self.allows(url) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.setValue("image/*,text/html;q=0.8,*/*;q=0.5", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        guard let reply = response as? HTTPURLResponse, (200..<300).contains(reply.statusCode) else { throw FaviconStore.Failure.status((response as? HTTPURLResponse)?.statusCode ?? 0) }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count >= Self.byteLimit { break }
        }
        return (data, reply.url ?? url)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
        request.url.flatMap(Self.allows) == true ? request : nil
    }

    /// https, a public name, and no private address behind it. Blocks on the system resolver, so it runs on the session's own queue or a task, never the main actor.
    static func allows(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host()?.lowercased(), FaviconPolicy.isPublicName(host) else { return false }
        return resolvesPublicly(host)
    }

    /// True when `host` resolves and every address it resolves to is public.
    static func resolvesPublicly(_ host: String) -> Bool {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: 0, ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return false }
        defer { freeaddrinfo(list) }
        var entry: UnsafeMutablePointer<addrinfo>? = first
        while let current = entry {
            guard let address = current.pointee.ai_addr, !isPrivate(address) else { return false }
            entry = current.pointee.ai_next
        }
        return true
    }

    /// Loopback, private, link-local, shared, multicast and unspecified addresses, for IPv4 and IPv6 (an IPv4 inside an IPv6 is judged as IPv4).
    static func isPrivate(_ address: UnsafePointer<sockaddr>) -> Bool {
        switch Int32(address.pointee.sa_family) {
        case AF_INET:
            return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { isPrivate(v4: withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) }) }
        case AF_INET6:
            let bytes = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) } }
            return isPrivate(v6: bytes)
        default:
            return true
        }
    }

    static func isPrivate(v4 b: [UInt8]) -> Bool {
        guard b.count == 4 else { return true }
        switch (b[0], b[1]) {
        case (0, _), (10, _), (127, _), (169, 254), (192, 168), (192, 0), (198, 18), (198, 19): return true
        case (100, 64...127), (172, 16...31): return true
        default: return b[0] >= 224
        }
    }

    static func isPrivate(v6 b: [UInt8]) -> Bool {
        guard b.count == 16 else { return true }
        if b[0..<10].allSatisfy({ $0 == 0 }) {
            if b[10] == 0xFF, b[11] == 0xFF { return isPrivate(v4: Array(b[12..<16])) }
            return true
        }
        if b[0] == 0x00, b[1] == 0x64, b[2] == 0xFF, b[3] == 0x9B, b[4..<12].allSatisfy({ $0 == 0 }) { return isPrivate(v4: Array(b[12..<16])) }
        return b[0] == 0xFF || b[0] & 0xFE == 0xFC || (b[0] == 0xFE && b[1] & 0xC0 == 0x80)
    }
}
