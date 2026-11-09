import Darwin
import Foundation
import os
@testable import RSandbox

struct FakeRequest: Sendable {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
    var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:] }
}

struct FakeReply: Sendable {
    var status = 200
    var headers: [String: String] = [:]
    var body = Data()

    static func json(_ status: Int = 200, _ object: Any, headers: [String: String] = [:]) -> FakeReply {
        FakeReply(status: status, headers: headers.merging(["Content-Type": "application/json"]) { $1 }, body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
    }
    static func empty(_ status: Int) -> FakeReply { FakeReply(status: status) }
}

/// A one-thread-per-connection HTTP/1.1 server on loopback, answering `Connection: close`. Enough to stand in for lume's hand-rolled server and for cua-spacesd.
final class FakeHTTPServer: Sendable {
    let port: UInt16
    private let stopped = OSAllocatedUnfairLock(initialState: false)
    private let closed = DispatchSemaphore(value: 0)

    init(_ handler: @escaping @Sendable (FakeRequest) -> FakeReply) throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(descriptor, 32) == 0 else { close(descriptor); throw POSIXError(.EADDRINUSE) }
        var name = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &name) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) } }
        self.port = UInt16(bigEndian: name.sin_port)
        let stopped = self.stopped, closed = self.closed
        Thread.detachNewThread {
            // Polled, so `stop` never races a blocked accept on a descriptor number that was reused.
            while !stopped.withLock({ $0 }) {
                var ready = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                guard poll(&ready, 1, 50) > 0 else { continue }
                let client = accept(descriptor, nil, nil)
                if client >= 0 { DispatchQueue.global().async { Self.serve(client, handler) } }
            }
            close(descriptor)
            closed.signal()
        }
    }

    func stop() {
        guard !stopped.withLock({ let was = $0; $0 = true; return was }) else { return }
        closed.wait()
    }

    var url: URL { URL(string: "http://127.0.0.1:\(port)")! }

    private static func serve(_ client: Int32, _ handler: @Sendable (FakeRequest) -> FakeReply) {
        defer { close(client) }
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        let separator = Data("\r\n\r\n".utf8)
        func fill() -> Bool {
            let count = recv(client, &chunk, chunk.count, 0)
            if count > 0 { buffer.append(contentsOf: chunk[0..<count]) }
            return count > 0
        }
        while buffer.range(of: separator) == nil { if !fill() { return } }
        let split = buffer.range(of: separator)!
        let head = String(decoding: buffer[..<split.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let line = head[0].split(separator: " ").map(String.init)
        guard line.count >= 2 else { return }
        var headers: [String: String] = [:]
        for field in head.dropFirst() { if let colon = field.firstIndex(of: ":") { headers[field[..<colon].lowercased()] = field[field.index(after: colon)...].trimmingCharacters(in: .whitespaces) } }
        let length = Int(headers["content-length"] ?? "") ?? 0
        var body = Data(buffer[split.upperBound...])
        while body.count < length { buffer = Data(); if !fill() { return }; body.append(buffer) }
        let reply = handler(FakeRequest(method: line[0], path: line[1], headers: headers, body: body.prefix(length)))
        var text = "HTTP/1.1 \(reply.status) X\r\nContent-Length: \(reply.body.count)\r\nConnection: close\r\n"
        for (key, value) in reply.headers { text += "\(key): \(value)\r\n" }
        let payload = Data((text + "\r\n").utf8) + reply.body
        _ = payload.withUnsafeBytes { send(client, $0.baseAddress, payload.count, 0) }
    }
}

/// cua-spacesd as libs/cua-spacesd/crates/cua-spacesd-server/src/http/mcp.rs answers: `/health` 204 unauthenticated, `/mcp` 401 without the bearer token, one `Mcp-Session-Id` per session.
final class FakeGuest: @unchecked Sendable {
    static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3])
    private struct State { var token = ""; var serving = true; var calls: [String] = []; var authorizations: [String] = []; var closed = 0 }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private(set) var server: FakeHTTPServer!

    init() throws {
        server = try FakeHTTPServer { [state] request in
            if request.path == "/health" { return .empty(state.withLock { $0.serving } ? 204 : 503) }
            guard request.path == "/mcp" else { return .empty(404) }
            let token = state.withLock { s in s.authorizations.append(request.headers["authorization"] ?? ""); return s.token }
            guard request.headers["authorization"] == "Bearer \(token)" else { return FakeReply(status: 401, body: Data("missing or invalid bearer token".utf8)) }
            if request.method == "DELETE" { state.withLock { $0.closed += 1 }; return .empty(204) }
            let message = request.json
            guard let method = message["method"] as? String else { return .empty(400) }
            let reply: ([String: Any]) -> FakeReply = { result in .json(200, ["jsonrpc": "2.0", "id": message["id"] ?? NSNull(), "result": result], headers: ["Mcp-Session-Id": "mcp-fake"]) }
            switch method {
            case "initialize": return reply(["protocolVersion": "2025-06-18", "capabilities": [:], "serverInfo": ["name": "cua-spacesd", "version": "0"]])
            case "tools/call":
                let name = (message["params"] as? [String: Any])?["name"] as? String ?? ""
                state.withLock { $0.calls.append(name) }
                if name == "get_desktop_state" { return reply(["content": [["type": "text", "text": "desktop"], ["type": "image", "data": Self.png.base64EncodedString(), "mimeType": "image/png"]]]) }
                return reply(["content": [["type": "text", "text": "1280x800"]]])
            default: return .empty(202)
            }
        }
    }

    var port: UInt16 { server.port }
    var token: String { get { state.withLock { $0.token } } set { state.withLock { $0.token = newValue } } }
    var serving: Bool { get { state.withLock { $0.serving } } set { state.withLock { $0.serving = newValue } } }
    var calls: [String] { state.withLock { $0.calls } }
    var authorizations: [String] { state.withLock { $0.authorizations } }
    var closedSessions: Int { state.withLock { $0.closed } }
    func stop() { server.stop() }
}

/// lume's HTTP API with the bodies and status codes of libs/lume/src/Server/Handlers.swift: errors are 400 `{"message"}`, a third macOS guest is 409, run is 202, stop and delete are 200,
/// `GET /lume/vms/:name` is a `VMDetails` with every optional field present (null when unset), and a run VM answers `stopped` until lume has taken it up.
final class FakeLume: @unchecked Sendable {
    struct VM: Sendable { var status: String; var ip: String?; var polls = 0; var shares: [String] = [] }
    private struct State {
        var vms: [String: VM] = [:]
        var log: [String] = []
        var runBodies: [Data] = []
        var startingPolls = 0
        var sshReplies: [Bool?] = []
        var sshAnswers: [Bool?] = []
        var runRefusal: (Int, String)?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let guest: FakeGuest
    private(set) var server: FakeHTTPServer!

    init(guest: FakeGuest) throws {
        self.guest = guest
        server = try FakeHTTPServer { [unowned self] request in handle(request) }
    }

    var url: URL { server.url }
    var log: [String] { state.withLock { $0.log } }
    var vms: [String: VM] { state.withLock { $0.vms } }
    var runBodies: [[String: Any]] { state.withLock { $0.runBodies }.map { (try? JSONSerialization.jsonObject(with: $0) as? [String: Any]) ?? [:] } }
    var sshAnswers: [Bool?] { state.withLock { $0.sshAnswers } }
    func add(_ name: String, status: String = "stopped") { state.withLock { $0.vms[name] = VM(status: status) } }
    func configure(startingPolls: Int = 0, sshReplies: [Bool?] = [], runRefusal: (Int, String)? = nil) {
        state.withLock { $0.startingPolls = startingPolls; $0.sshReplies = sshReplies; $0.runRefusal = runRefusal }
    }
    func stop() { server.stop() }

    private func details(_ name: String, _ vm: VM, _ s: inout State) -> [String: Any] {
        let running = vm.status == "running"
        var ssh: Any = NSNull()
        if running, vm.ip != nil {
            let answer = s.sshReplies.isEmpty ? true : s.sshReplies.removeFirst()
            s.sshAnswers.append(answer); ssh = answer ?? NSNull()
        }
        return ["name": name, "os": "macOS", "cpuCount": 4, "memorySize": 8 << 30, "diskSize": ["allocated": 1 << 30, "total": 50 << 30], "display": "1024x768", "status": vm.status,
                "provisioningOperation": NSNull(), "vncUrl": NSNull(), "ipAddress": running ? (vm.ip ?? NSNull()) : NSNull(), "sshAvailable": ssh, "locationName": "home",
                "sharedDirectories": NSNull(), "networkMode": "nat", "downloadProgress": NSNull(), "machineIdentifier": "AAAA", "macAddress": "aa:bb:cc:dd:ee:ff", "savedState": false]
    }

    private func refusal(_ message: String) -> FakeReply { .json(400, ["message": message]) }

    private func handle(_ request: FakeRequest) -> FakeReply {
        let path = request.path.split(separator: "?")[0].split(separator: "/").map { String($0).removingPercentEncoding ?? String($0) }
        guard path.count >= 2, path[0] == "lume" else { return .empty(404) }
        state.withLock { $0.log.append("\(request.method) \(request.path)") }
        switch (request.method, path.dropFirst().joined(separator: "/"), path.count) {
        case ("GET", "host/status", _):
            return state.withLock { s in
                let running = s.vms.values.filter { $0.status == "running" }.count
                return .json(200, ["status": "healthy", "vm_count": running, "max_vms": 2, "available_slots": max(0, 2 - running), "version": "0.3.9"])
            }
        case ("GET", "vms", 2):
            return state.withLock { s in .json(200, s.vms.sorted { $0.key < $1.key }.map { details($0.key, $0.value, &s) }) }
        case ("POST", "vms/clone", _):
            return state.withLock { s in
                guard let source = request.json["name"] as? String, let name = request.json["newName"] as? String else { return refusal("Invalid request body") }
                guard s.vms[source] != nil else { return refusal("Virtual machine not found: \(source)") }
                guard s.vms[name] == nil else { return refusal("Virtual machine already exists: \(name)") }
                s.vms[name] = VM(status: "stopped")
                return .json(200, ["message": "VM cloned successfully", "source": source, "destination": name])
            }
        case ("GET", _, 3) where path[1] == "vms":
            return state.withLock { s in
                guard var vm = s.vms[path[2]] else { return refusal("Virtual machine not found: \(path[2])") }
                if vm.status == "starting" {
                    if vm.polls > 0 { vm.polls -= 1; s.vms[path[2]] = vm; return .json(200, details(path[2], VM(status: "stopped"), &s)) }
                    vm.status = "running"; vm.ip = "127.0.0.1"; s.vms[path[2]] = vm
                }
                return .json(200, details(path[2], vm, &s))
            }
        case ("DELETE", _, 3) where path[1] == "vms":
            return state.withLock { s in
                guard s.vms.removeValue(forKey: path[2]) != nil else { return refusal("Virtual machine not found: \(path[2])") }
                return FakeReply(status: 200)
            }
        case ("POST", _, 4) where path[1] == "vms" && path[3] == "run":
            return state.withLock { s in
                guard var vm = s.vms[path[2]] else { return refusal("Virtual machine not found: \(path[2])") }
                if let (status, message) = s.runRefusal { return .json(status, ["message": message]) }
                let shares = (request.json["sharedDirectories"] as? [[String: Any]])?.compactMap { $0["hostPath"] as? String } ?? []
                for share in shares {
                    for file in ["\(share)/env-token"] where FileManager.default.fileExists(atPath: file) {
                        guest.token = (try? String(contentsOfFile: file, encoding: .utf8)) ?? ""
                    }
                }
                vm.status = "starting"; vm.polls = s.startingPolls; vm.shares = shares; s.vms[path[2]] = vm
                s.runBodies.append(request.body)
                return .json(202, ["message": "VM start initiated", "name": path[2], "status": "pending"])
            }
        case ("POST", _, 4) where path[1] == "vms" && path[3] == "stop":
            return state.withLock { s in
                guard var vm = s.vms[path[2]] else { return refusal("Virtual machine not found: \(path[2])") }
                guard vm.status != "stopped" else { return refusal("Virtual machine is not running: \(path[2])") }
                vm.status = "stopped"; vm.ip = nil; s.vms[path[2]] = vm
                s.log[s.log.count - 1] += " force=\(request.json["force"] as? Bool ?? false)"
                return .json(200, ["message": "VM stopped successfully"])
            }
        case ("POST", _, 4) where path[1] == "vms" && path[3] == "rename":
            return state.withLock { s in
                guard let vm = s.vms.removeValue(forKey: path[2]), let name = request.json["newName"] as? String else { return refusal("Virtual machine not found: \(path[2])") }
                s.vms[name] = vm
                return .json(200, ["message": "VM renamed", "name": name])
            }
        default: return .empty(404)
        }
    }
}
