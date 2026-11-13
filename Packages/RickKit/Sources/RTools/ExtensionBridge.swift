import Darwin
import Foundation
import os
import RChat

enum UnixSocket {
    /// `sun_path` holds 103 bytes and a longer path would be cut silently, which can reach the wrong node.
    static func address(_ path: String) throws -> sockaddr_un {
        let bytes = Array(path.utf8)
        guard bytes.count <= 103 else { throw ChatError.invalidRequest("Socket path is \(bytes.count) bytes, over the 103 a Unix socket allows.") }
        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        return addr
    }

    static func make() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ChatError.invalidRequest("socket: \(String(cString: strerror(errno)))") }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    static func connect(_ path: String) throws -> Int32 {
        var addr = try address(path)
        let fd = try make()
        let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard rc == 0 else { let why = String(cString: strerror(errno)); Darwin.close(fd); throw ChatError.invalidRequest("connect: \(why)") }
        return fd
    }

    /// Writes all of `data`, or false when the peer stops reading for `timeout` milliseconds or goes away.
    static func write(_ fd: Int32, _ data: Data, timeout: Int32 = 10_000) -> Bool {
        var sent = 0
        while sent < data.count {
            var ready = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&ready, 1, timeout) > 0 else { return false }
            let n = data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress! + sent, data.count - sent, MSG_DONTWAIT) }
            if n < 0 { if errno == EAGAIN || errno == EINTR { continue }; return false }
            sent += n
        }
        return true
    }

    /// Calls `onLine` for each newline-ended line until the peer closes, or until a line grows past `limit` bytes, which ends the read.
    static func lines(_ fd: Int32, limit: Int, _ onLine: (Data) -> Bool) {
        var buffer = Data(), chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { if n < 0, errno == EINTR { continue }; return }
            buffer.append(contentsOf: chunk[..<n])
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                if !line.isEmpty, !onLine(line) { return }
            }
            if buffer.count > limit { return }
        }
    }
}

/// The app's end of the browser extension link: a Unix socket in an owner-only folder that `rick nm-host` connects to.
/// A peer sends the folder's random token first, so another local process cannot drive the browser through the socket.
public final class ExtensionBridge: @unchecked Sendable {
    public static let socketName = "bridge.sock"
    public static let tokenName = "token"
    /// What one line may hold, which is one snapshot with room to spare.
    static let maxLine = 8 << 20

    private final class Link: @unchecked Sendable {
        let fd: Int32
        private let writing = NSLock()
        private let open = OSAllocatedUnfairLock(initialState: true)
        init(fd: Int32) { self.fd = fd }
        func send(_ data: Data) -> Bool { writing.withLock { open.withLock { $0 } && UnixSocket.write(fd, data) } }
        func close() { open.withLock { if $0 { shutdown(fd, SHUT_RDWR) } } }
        /// Closes the descriptor once nothing can write or shut it down, so a stale link never acts on a number another socket has reused.
        func release() {
            open.withLock { if $0 { shutdown(fd, SHUT_RDWR) }; $0 = false }
            writing.withLock { _ = Darwin.close(fd) }
        }
    }
    private struct Pending { let peer: UUID; let resume: CheckedContinuation<JSONValue, Error> }
    private struct State {
        var listener: Int32 = -1
        var running = false
        var peers: [String: (id: UUID, link: Link)] = [:]
        var pending: [Int: Pending] = [:]
        var next = 0
        var active: String?
        var agreed: Set<String> = []
    }
    private let directory: URL
    private let state = OSAllocatedUnfairLock(initialState: State())
    /// Never mutated after init, so every request may encode with it at once.
    private let encoder = JSONEncoder()

    public init(directory: URL) { self.directory = directory }

    private var socketPath: String { directory.appendingPathComponent(Self.socketName).path }

    public func start() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(directory.path, 0o700)
        let token = try Self.randomToken()
        let tokenFile = directory.appendingPathComponent(Self.tokenName)
        try Data(token.utf8).write(to: tokenFile, options: .atomic)
        chmod(tokenFile.path, 0o600)
        unlink(socketPath)
        var addr = try UnixSocket.address(socketPath)
        let fd = try UnixSocket.make()
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        let why = String(cString: strerror(errno))
        guard bound == 0, listen(fd, 8) == 0 else { Darwin.close(fd); throw ChatError.invalidRequest("Browser bridge: \(why)") }
        chmod(socketPath, 0o600)
        state.withLock { $0.listener = fd; $0.running = true }
        Thread.detachNewThread { [self] in accept(fd, token: token) }
    }

    public func stop() {
        let links = state.withLock { s -> [Link] in s.running = false; return s.peers.values.map(\.link) }
        links.forEach { $0.close() }
        unlink(socketPath)
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(Self.tokenName))
    }

    /// The browsers whose extension is connected now, by key.
    public var connected: Set<String> { state.withLock { Set($0.peers.keys) } }

    /// The browser a `browse` session is on, set from `open` until `close`, so a dropped link fails the session instead of moving it to another browser.
    var active: String? {
        get { state.withLock { $0.active } }
        set { state.withLock { $0.active = newValue } }
    }

    /// True the first time a browser is asked about, so the first use can be put to the user once.
    func firstUse(_ browser: String) -> Bool { state.withLock { $0.agreed.insert(browser).inserted } }
    func forget(_ browser: String) { state.withLock { _ = $0.agreed.remove(browser) } }

    func request(_ browser: String, _ op: String, _ args: [String: JSONValue] = [:], timeout: Duration = .seconds(20)) async throws -> JSONValue {
        try await withCheckedThrowingContinuation { continuation in
            let sent = state.withLock { s -> (id: Int, link: Link)? in
                guard let peer = s.peers[browser] else { return nil }
                s.next += 1
                s.pending[s.next] = Pending(peer: peer.id, resume: continuation)
                return (s.next, peer.link)
            }
            guard let (id, link) = sent else { continuation.resume(throwing: ChatError.invalidRequest("The browser extension is not connected.")); return }
            var message = args
            message["op"] = .string(op); message["id"] = .number(Double(id))
            let line = (try? encoder.encode(JSONValue.object(message))) ?? Data()
            guard line.count < ExtensionHost.maxToBrowser, link.send(line + [0x0A]) else {
                finish(id, .failure(ChatError.invalidRequest("The browser extension did not take that request.")))
                return
            }
            Task { try? await Task.sleep(for: timeout); finish(id, .failure(ChatError.invalidRequest("The browser did not answer \(op) in time."))) }
        }
    }

    private func finish(_ id: Int, _ result: Result<JSONValue, Error>) {
        state.withLock { $0.pending.removeValue(forKey: id) }?.resume.resume(with: result)
    }

    private func accept(_ listener: Int32, token: String) {
        defer { Darwin.close(listener) }
        while state.withLock({ $0.running }) {
            var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 200) > 0 else { continue }
            let fd = Darwin.accept(listener, nil, nil)
            if fd >= 0 { Thread.detachNewThread { [self] in serve(fd, token: token) } }
        }
    }

    private func serve(_ fd: Int32, token: String) {
        let link = Link(fd: fd), id = UUID()
        var browser: String?
        defer {
            if let browser { drop(browser, id) }
            link.release()
        }
        var greeted = false, app = ""
        let decoder = JSONDecoder()
        UnixSocket.lines(fd, limit: Self.maxLine) { line in
            guard let message = try? decoder.decode(JSONValue.self, from: line) else { return false }
            guard greeted else {
                guard message["token"]?.string == token else { return false }
                greeted = true
                app = message["app"]?.string ?? ""
                return true
            }
            if browser == nil {
                guard message["type"]?.string == "hello", let reported = message["browser"]?.string, reported.wholeMatch(of: /[a-z]{1,16}/) != nil else { return false }
                let key = ExtensionTarget.running(at: app)?.key ?? reported
                browser = key
                let old = state.withLock { s -> Link? in defer { s.peers[key] = (id, link) }; return s.peers[key]?.link }
                old?.close()
                return true
            }
            if let number = message["id"].flatMap({ if case .number(let n) = $0 { Int(n) } else { nil } }) {
                finish(number, message["ok"] == .bool(true) ? .success(message["result"] ?? .null)
                       : .failure(ChatError.invalidRequest(message["error"]?.string ?? "The browser could not do that.")))
            }
            return true
        }
    }

    private func drop(_ browser: String, _ id: UUID) {
        let lost = state.withLock { s -> [Pending] in
            if s.peers[browser]?.id == id { s.peers[browser] = nil }
            let mine = s.pending.filter { $0.value.peer == id }
            mine.keys.forEach { s.pending[$0] = nil }
            return Array(mine.values)
        }
        lost.forEach { $0.resume.resume(throwing: ChatError.invalidRequest("The browser disconnected from Rick while it was working.")) }
    }

    private static func randomToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw ChatError.invalidRequest("No random bytes for the browser token.") }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
