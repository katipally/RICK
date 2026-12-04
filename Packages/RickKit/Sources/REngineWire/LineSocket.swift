import Darwin
import Foundation
import os

package struct SocketError: Error, LocalizedError {
    package let message: String
    package init(message: String) { self.message = message }
    package var errorDescription: String? { message }
    package static func errno(_ what: String) -> SocketError { SocketError(message: "\(what): \(String(cString: strerror(Darwin.errno)))") }
}

package enum Posix {
    /// `sun_path` holds 103 bytes and a longer path would be cut silently, which can bind or reach the wrong node.
    package static let maxPath = 103

    package static func address(_ path: String) throws -> sockaddr_un {
        let bytes = Array(path.utf8)
        guard bytes.count <= maxPath else { throw SocketError(message: "Socket path is \(bytes.count) bytes, over the \(maxPath) a Unix socket allows.") }
        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        return addr
    }

    package static func socket() throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError.errno("socket") }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    /// Connects, or returns the errno of the failure so a caller can tell a dead socket file from a missing one.
    package static func connect(_ path: String) throws -> (fd: Int32, errno: Int32?) {
        var addr = try address(path)
        let fd = try socket()
        let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard rc == 0 else { let code = Darwin.errno; Darwin.close(fd); return (-1, code) }
        return (fd, nil)
    }
}

/// One socket as lines in and chunks out, on a thread each so a stalled peer never holds a cooperative thread.
/// A peer that leaves more than `outboundCap` bytes unread, or stops reading for `writeTimeout`, is disconnected and resumes by `seq`.
package final class Connection: @unchecked Sendable {
    private struct State { var chunks: [Data] = [], queued = 0, closed = false, live = 2 }
    private let fd: Int32
    /// The process on the other end, as the kernel reports it. Zero when it cannot say.
    package let peerPID: Int32
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let wake = DispatchSemaphore(value: 0)
    private let outboundCap: Int
    private let writeTimeout: Int32

    /// Longest line accepted. Longer input closes the connection.
    package static let maxLine = 1 << 20

    package init(fd: Int32, outboundCap: Int = 8 << 20, writeTimeout: Duration = .seconds(10)) {
        self.fd = fd; self.outboundCap = outboundCap
        var pid: pid_t = 0, size = socklen_t(MemoryLayout<pid_t>.size)
        // LOCAL_PEERPID is 0x002 and not exported to Swift.
        peerPID = getsockopt(fd, SOL_LOCAL, 0x002, &pid, &size) == 0 ? pid : 0
        self.writeTimeout = Int32(min(writeTimeout.components.seconds * 1000, Int64(Int32.max)))
    }

    package func start(onLine: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable () -> Void) {
        Thread.detachNewThread { [self] in
            defer { retire(); onClose() }
            // `start` is where the next line begins and `scanned` how much of `buffer` is known to hold no newline, so a long line is searched once and the buffer is compacted once per read. O(bytes read).
            var buffer = Data(), chunk = [UInt8](repeating: 0, count: 65536), start = 0, scanned = 0
            while true {
                let n = read(fd, &chunk, chunk.count)
                if n <= 0 { if n < 0, errno == EINTR { continue }; break }
                buffer.append(contentsOf: chunk[..<n])
                while let newline = buffer[max(start, scanned)...].firstIndex(of: 0x0A) {
                    if newline > start { onLine(buffer.subdata(in: start..<newline)) }
                    start = newline + 1
                }
                if start > 0 { buffer.removeSubrange(0..<start) }
                (start, scanned) = (0, buffer.count)
                if buffer.count > Self.maxLine { break }
            }
            close()
        }
        Thread.detachNewThread { [self] in
            defer { retire() }
            while true {
                wake.wait()
                let (batch, closed) = state.withLock { s -> ([Data], Bool) in defer { s.chunks = []; s.queued = 0 }; return (s.chunks, s.closed) }
                for data in batch where !write(data) { close(); return }
                if closed { return }
            }
        }
    }

    /// Queues `data`. False once the connection is closed, including when this call closed it for being too far behind.
    @discardableResult
    package func send(_ data: Data) -> Bool {
        let accepted = state.withLock { s -> Bool in
            guard !s.closed else { return false }
            guard s.queued + data.count <= outboundCap else { return false }
            s.chunks.append(data); s.queued += data.count
            return true
        }
        if accepted { wake.signal() } else { close() }
        return accepted
    }

    package func close() {
        let first = state.withLock { s -> Bool in defer { s.closed = true }; return !s.closed }
        guard first else { return }
        shutdown(fd, SHUT_RDWR)
        wake.signal()
    }

    /// Closes the descriptor once both threads are done with it, or at once when `start` never ran.
    package func discard() { close(); retire(count: 2) }

    private func retire(count: Int = 1) {
        let last = state.withLock { s -> Bool in s.live -= count; return s.live <= 0 }
        if last { Darwin.close(fd) }
    }

    private func write(_ data: Data) -> Bool {
        var sent = 0
        while sent < data.count {
            var ready = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&ready, 1, writeTimeout) > 0 else { return false }
            let n = data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress! + sent, data.count - sent, MSG_DONTWAIT) }
            if n < 0 { if errno == EAGAIN || errno == EINTR { continue }; return false }
            sent += n
        }
        return true
    }
}
