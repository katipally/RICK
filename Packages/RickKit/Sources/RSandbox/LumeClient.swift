import Foundation
import RChat

public enum SandboxError: Error, LocalizedError, Sendable, Equatable {
    case disabled
    case lumeMissing
    case lumeURL(String)
    case lumeUnreachable(String)
    case lume(String)
    case hostFull(String)
    case lowDisk
    case sharedFolder(String)
    case guestUnreachable(String)
    case stopped

    public var errorDescription: String? {
        switch self {
        case .disabled: "The sandbox is off. Turn it on in Settings."
        case .lumeMissing: "lume is not installed. Install it from github.com/trycua/cua (libs/lume), then try again."
        case .lumeURL(let url): "The sandbox address \(url) is not usable. Use http://localhost with a port."
        case .lumeUnreachable(let url): "lume is not answering at \(url) and could not be started. Run `lume serve` and try again."
        case .lume(let message): "lume: \(message)"
        case .hostFull(let message): "No macOS VM slot is free (this Mac runs at most 2). \(message)"
        case .lowDisk: "Not enough free disk space for the sandbox image. Free about 30 GB and try again."
        case .sharedFolder(let path): "The shared folder \(path) does not exist. Fix it in Settings."
        case .guestUnreachable(let detail): "The sandbox VM started but its control daemon never answered. \(detail)"
        case .stopped: "The sandbox was stopped."
        }
    }
}

/// A VM as `GET /lume/vms` and `GET /lume/vms/:name` describe it. Only the fields Rick reads, all tolerant of lume versions that omit them.
/// While an image downloads, the get answers a short `pulling` body with `downloadProgress` in percent.
public struct LumeVM: Codable, Sendable, Equatable {
    public let name: String
    public let status: String
    public let os: String?
    public let ipAddress: String?
    public let sshAvailable: Bool?
    public let downloadProgress: Double?

    public var isRunning: Bool { status == "running" }
}

/// `GET /lume/host/status`: capacity as lume sees it, which counts VMs started outside Rick too.
public struct LumeHost: Decodable, Sendable, Equatable {
    public let status: String
    public let vmCount: Int
    public let maxVMs: Int
    public let availableSlots: Int
    public let version: String

    private enum CodingKeys: String, CodingKey {
        case status, version
        case vmCount = "vm_count", maxVMs = "max_vms", availableSlots = "available_slots"
    }
}

/// The lume HTTP API (libs/lume/src/Server/Server.swift). Every call is bounded, so a hung server never holds a task.
public struct LumeClient: Sendable {
    public let baseURL: URL
    private let session: URLSession

    public init(baseURL: URL) {
        self.baseURL = baseURL
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForResource = 300
        settings.waitsForConnectivity = false
        settings.urlCache = nil; settings.httpShouldSetCookies = false
        // Loopback only: a system proxy must never see this traffic.
        settings.connectionProxyDictionary = [:]
        session = URLSession(configuration: settings)
    }

    private struct APIMessage: Decodable { let message: String }

    /// lume answers a refusal with 400 and `{"message": ...}`, a full host with 409.
    private func send(_ method: String, _ path: String, _ body: JSONValue? = nil, timeout: TimeInterval = 20) async throws -> Data {
        guard let url = URL(string: path, relativeTo: baseURL) else { throw SandboxError.lumeURL(baseURL.absoluteString) }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch let error as URLError {
            switch error.code {
            case .cancelled: throw CancellationError()
            case .timedOut: throw SandboxError.lume("did not answer within \(Int(timeout)) seconds")
            default: throw SandboxError.lumeUnreachable(baseURL.absoluteString)
            }
        }
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw SandboxError.lume("sent an invalid response") }
        guard status < 400 else {
            let message = (try? JSONDecoder().decode(APIMessage.self, from: data))?.message ?? String(decoding: data.prefix(300), as: UTF8.self)
            throw status == 409 ? SandboxError.hostFull(message) : SandboxError.lume(message)
        }
        return data
    }

    /// Whether a lume server answers. Never throws: this is the probe that decides whether to start one.
    public func isUp() async -> Bool { (try? await hostStatus(timeout: 2)) != nil }

    public func hostStatus(timeout: TimeInterval = 10) async throws -> LumeHost {
        try JSONDecoder().decode(LumeHost.self, from: try await send("GET", "/lume/host/status", timeout: timeout))
    }

    public func list() async throws -> [LumeVM] {
        try JSONDecoder().decode([LumeVM].self, from: try await send("GET", "/lume/vms"))
    }

    /// Nil when no VM has the name. lume reports that as a 400 whose message starts with "Virtual machine not found".
    public func get(_ name: String) async throws -> LumeVM? {
        do { return try JSONDecoder().decode(LumeVM.self, from: try await send("GET", "/lume/vms/\(Self.path(name))")) }
        catch SandboxError.lume(let message) where message.contains("not found") { return nil }
    }

    /// An APFS clone of a stopped VM, with its own MAC address and machine identifier.
    public func clone(_ source: String, to name: String) async throws {
        _ = try await send("POST", "/lume/vms/clone", .object(["name": .string(source), "newName": .string(name)]), timeout: 120)
    }

    /// Starts headless and returns at once (202); poll `get` for the address. Each shared folder is mounted read-only in the guest under `/Volumes/My Shared Files/<last path component>`.
    public func run(_ name: String, readOnlyShares: [URL]) async throws {
        let shares = readOnlyShares.map { JSONValue.object(["hostPath": .string($0.path), "readOnly": .bool(true)]) }
        _ = try await send("POST", "/lume/vms/\(Self.path(name))/run",
                           .object(["noDisplay": .bool(true), "vnc": .string("disabled"), "clipboard": .bool(false), "sharedDirectories": .array(shares)]), timeout: 60)
    }

    /// lume holds the reply for about five seconds after the VM is down, so the call gets a generous bound.
    public func stop(_ name: String, force: Bool) async throws {
        _ = try await send("POST", "/lume/vms/\(Self.path(name))/stop", .object(["force": .bool(force), "timeout": .number(force ? 0 : 10)]), timeout: 60)
    }

    public func delete(_ name: String) async throws {
        _ = try await send("DELETE", "/lume/vms/\(Self.path(name))", timeout: 60)
    }

    public func rename(_ name: String, to newName: String) async throws {
        _ = try await send("POST", "/lume/vms/\(Self.path(name))/rename", .object(["newName": .string(newName)]))
    }

    /// Starts a cancellable background pull (202) of `image` into a stopped VM called `name`.
    /// lume's hand-rolled server can answer a fresh connection's first body with a spurious "Invalid request body", so that one answer is retried.
    public func pull(_ image: String, as name: String) async throws {
        let (registry, organization, reference) = Self.split(image)
        let body = JSONValue.object(["image": .string(reference), "name": .string(name), "registry": .string(registry), "organization": .string(organization)])
        for attempt in 1...3 {
            do { _ = try await send("POST", "/lume/pull/start", body, timeout: 30); return }
            catch SandboxError.lume(let message) where message.contains("Invalid request body") && attempt < 3 { try await Task.sleep(for: .seconds(1)) }
        }
    }

    /// Stops the pull that `pull` started and waits for lume to clean up. A name with no pull running is not an error.
    public func cancelPull(_ name: String) async {
        _ = try? await send("POST", "/lume/pull/cancel", .object(["name": .string(name)]), timeout: 40)
    }

    /// `ghcr.io/trycua/macos:26` into registry, organization and `macos:26`; a bare `macos:26` keeps lume's own defaults (ghcr.io, trycua).
    static func split(_ image: String) -> (registry: String, organization: String, reference: String) {
        let parts = image.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3, parts[0].contains(".") else { return ("ghcr.io", "trycua", image) }
        return (parts[0], parts[1], parts[2...].joined(separator: "/"))
    }

    private static func path(_ name: String) -> String { name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name }
}
