import Darwin
import Foundation
import Network
import Testing
@testable import RMCP

/// Answers each connection with `script` on a loopback port, then closes it.
private final class LoopbackServer: @unchecked Sendable {
    let port: UInt16
    private let listener: Int32
    init(_ script: @escaping @Sendable (Int32) -> Void) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        listen(fd, 4)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        listener = fd; port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            var request = [UInt8](repeating: 0, count: 4096)
            _ = read(client, &request, request.count)
            script(client)
            close(client)
        }
    }
    deinit { close(listener) }
    static func send(_ fd: Int32, _ text: String) { let bytes = Array(text.utf8); _ = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, bytes.count, 0) } }

    func get() async throws -> MCPPinned.Reply {
        try await MCPPinned.exchange(Data("GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n".utf8), to: ["127.0.0.1"], port: NWEndpoint.Port(rawValue: port)!, host: "localhost", tls: false)
    }
}

@Test func aReplyThatStatesItsLengthEndsWithoutWaitingForTheServerToClose() async throws {
    let server = LoopbackServer { fd in LoopbackServer.send(fd, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello"); sleep(3) }
    let started = ContinuousClock.now
    let reply = try await server.get()
    #expect(reply.body == Data("hello".utf8) && ContinuousClock.now - started < .seconds(2))
}

@Test func aChunkWhoseTextEndsLikeTheLastChunkDoesNotEndTheReplyEarly() async throws {
    let server = LoopbackServer { fd in
        LoopbackServer.send(fd, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nab0\r\n\r\n")
        usleep(200_000)
        LoopbackServer.send(fd, "3\r\nxyz\r\n0\r\n\r\n")
    }
    #expect(String(decoding: try await server.get().body, as: UTF8.self) == "ab0\r\nxyz")
}
