import Foundation
import os
import RChat

/// The computer driver Rick runs in its own process. RComputerNative links it and installs it; this package never depends on the library, so it builds and tests without it.
public protocol CuaDriverBackend: Sendable {
    /// The tool's MCP `tools/call` result.
    func call(name: String, arguments: JSONValue) async throws -> JSONValue
    /// Abandons every call now running.
    func cancel() async
    /// Ends the driver for good. Later calls fail.
    func stop() async
}

/// One door to the driver. Its tools change focus and the pointer for the whole machine, so calls run one at a time, in order.
public actor CuaDriverHost {
    public static let shared = CuaDriverHost()

    private static let callTimeout = Duration.seconds(120)
    private let backend: OSAllocatedUnfairLock<(any CuaDriverBackend)?>
    private var current: (any CuaDriverBackend)? { backend.withLock { $0 } }
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    public init(backend: (any CuaDriverBackend)? = nil) { self.backend = OSAllocatedUnfairLock(initialState: backend) }

    public static func install(backend: any CuaDriverBackend) { shared.backend.withLock { $0 = backend } }

    public func call(name: String, arguments: JSONValue) async throws -> JSONValue {
        guard let backend = current else { throw ChatError.unavailable("The computer driver is not linked into this build.") }
        await acquire(); defer { release() }
        try Task.checkCancellation()
        return try await withThrowingTaskGroup(of: JSONValue?.self) { group in
            group.addTask { try await backend.call(name: name, arguments: arguments) }
            group.addTask { try await Task.sleep(for: Self.callTimeout); return nil }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let result = first else { throw ChatError.unavailable("The computer driver took too long to answer.") }
            return result
        }
    }

    /// Abandons the call now running. The next call runs as usual.
    public func cancelInFlight() async { await current?.cancel() }

    /// Ends the driver for good, for a quit.
    public func stop() async { await current?.stop() }

    private func acquire() async {
        if busy { await withCheckedContinuation { waiting.append($0) } } else { busy = true }
    }

    private func release() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }
}
