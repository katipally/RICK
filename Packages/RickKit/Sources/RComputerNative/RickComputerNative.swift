import AppKit
import CRickComputer
import Foundation
import os
import RChat
import RComputer
import RDesign
import RHome
import SwiftUI

/// The computer driver (librick_computer.a) running inside Rick's own process, so macOS judges its Accessibility and Screen Recording access as Rick's.
/// Starts on the first call, so a Rick that never uses the computer never pays for the driver's runtime, threads and cursor windows. Every call waits for the start.
public final class RickComputerNative: DriverBackend {
    private let started = OSAllocatedUnfairLock<Task<Void, any Error>?>(initialState: nil)
    private let active = OSAllocatedUnfairLock(initialState: [ObjectIdentifier: Pending]())

    public init() {}

    private var ready: Task<Void, any Error> {
        started.withLock { task in
            if let task { return task }
            let made = Task.detached(priority: .userInitiated) {
                try Self.start()
                await Self.attachOverlay()
            }
            task = made
            return made
        }
    }

    public func call(name: String, arguments: JSONValue) async throws -> JSONValue {
        try await ready.value
        let json = String(decoding: try JSONEncoder().encode(arguments), as: UTF8.self)
        return try await run(survivesStop: name == "end_session") { completion, context, operation in
            name.withCString { name in json.withCString { rick_computer_call(name, $0, completion, context, operation) } }
        }
    }

    public func cancel() async {
        let calls = active.withLock { $0.values.filter { !$0.survivesStop } }
        for call in calls { call.cancel() }
    }

    public func stop() async {
        guard let task = started.withLock({ $0 }), (try? await task.value) != nil else { return }
        _ = try? await run { rick_computer_stop($0, $1, $2) }
    }

    /// The agent cursor, drawn in Rick's own windows once the driver is up. A failure leaves Rick without a cursor and nothing else.
    @MainActor private static func attachOverlay() {
        let status = rick_computer_attach_overlay()
        if status != Int32(RICK_STATUS_OK.rawValue) { RickLog.error("The agent cursor could not attach (driver status \(status)). The driver log says why.") }
    }

    /// Takes the cursor windows down before the driver stops. Waits at most a second.
    @MainActor public func detachOverlay() {
        guard started.withLock({ $0 }) != nil else { return }
        let status = rick_computer_detach_overlay()
        if status != Int32(RICK_STATUS_OK.rawValue) { RickLog.error("The agent cursor could not detach (driver status \(status)).") }
    }

    private static func start() throws {
        let home = RickHome.resolved()
        let options = Options(hostBundleID: Bundle.main.bundleIdentifier ?? "", stateDir: home.root.appendingPathComponent("computer", isDirectory: true).path,
                              logPath: home.logs.appendingPathComponent("computer.log").path)
        try FileManager.default.createDirectory(at: home.logs, withIntermediateDirectories: true)
        let status = String(decoding: try JSONEncoder().encode(options), as: UTF8.self).withCString { rick_computer_start($0) }
        guard status == Int32(RICK_STATUS_OK.rawValue) else { throw ChatError.unavailable("The computer driver did not start (status \(status)). Its log is \(options.logPath).") }
    }

    private struct Options: Encodable {
        struct Cursor: Encodable {
            let enabled = true
            /// The agent cursor is drawn in the notch's black, from the same token, as sRGB bytes.
            let fill: [UInt8] = {
                let color = NSColor(Color.rickNotch).usingColorSpace(.sRGB) ?? .black
                return [color.redComponent, color.greenComponent, color.blueComponent].map { UInt8((min(max($0, 0), 1) * 255).rounded()) }
            }()
        }
        let hostBundleID: String, stateDir: String, logPath: String
        let cursor = Cursor()
        enum CodingKeys: String, CodingKey { case hostBundleID = "host_bundle_id", stateDir = "state_dir", logPath = "log_path", cursor }
    }

    /// Starts one driver operation and waits for its completion. Cancelling the task cancels the operation. A `survivesStop` one is spared by `cancel()`, which Stop Everything calls while a turn's `end_session` may still be running and has to release the foreground hold.
    private func run(survivesStop: Bool = false, _ launch: (RickCompletion, UnsafeMutableRawPointer, UnsafeMutablePointer<OpaquePointer?>) -> Int32) async throws -> JSONValue {
        let pending = Pending(survivesStop: survivesStop)
        active.withLock { $0[ObjectIdentifier(pending)] = pending }
        defer { active.withLock { _ = $0.removeValue(forKey: ObjectIdentifier(pending)) } }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<JSONValue, any Error>) in
                pending.continuation = continuation
                let context = Unmanaged.passRetained(pending).toOpaque()
                var operation: OpaquePointer?
                let status = launch(Self.completion, context, &operation)
                if status == Int32(RICK_STATUS_OK.rawValue) { pending.attach(operation) } else {
                    Unmanaged<Pending>.fromOpaque(context).release()
                    continuation.resume(throwing: Self.failure(status, ""))
                }
            }
        } onCancel: { pending.cancel() }
    }

    private static func failure(_ status: Int32, _ detail: String) -> any Error {
        switch status {
        case Int32(RICK_STATUS_CANCELLED.rawValue): CancellationError()
        case Int32(RICK_STATUS_SHUTDOWN.rawValue): ChatError.unavailable("The computer driver has stopped.")
        default: ChatError.unavailable(detail.isEmpty ? "The computer driver failed (status \(status))." : detail)
        }
    }

    /// Runs on a driver thread: copies the bytes out, frees them, and hands the result back. It never touches anything else.
    private static let completion: RickCompletion = { context, status, result, error in
        var (result, error) = (result, error)
        func take(_ buffer: inout RickBuffer) -> Data {
            defer { rick_computer_buffer_free(&buffer) }
            return buffer.data.map { Data(bytes: $0, count: buffer.len) } ?? Data()
        }
        let (resultBytes, errorBytes) = (take(&result), take(&error))
        let pending = Unmanaged<Pending>.fromOpaque(context!).takeRetainedValue()
        pending.finish()
        guard status == Int32(RICK_STATUS_OK.rawValue) else {
            pending.continuation?.resume(throwing: failure(status, String(decoding: errorBytes, as: UTF8.self)))
            return
        }
        do { pending.continuation?.resume(returning: try JSONDecoder().decode(JSONValue.self, from: resultBytes)) }
        catch { pending.continuation?.resume(throwing: ChatError.unavailable("The computer driver sent a result Rick could not read.")) }
    }

    /// One operation in flight. The driver's token is released once both its completion has fired and the token has arrived, in whichever order.
    private final class Pending: @unchecked Sendable {
        var continuation: CheckedContinuation<JSONValue, any Error>?
        let survivesStop: Bool
        private struct State { var operation: OpaquePointer?; var finished = false; var cancelled = false }
        private let state = OSAllocatedUnfairLock(uncheckedState: State())

        init(survivesStop: Bool) { self.survivesStop = survivesStop }

        func attach(_ operation: OpaquePointer?) {
            state.withLockUnchecked {
                if $0.finished { rick_computer_release(operation) } else {
                    $0.operation = operation
                    if $0.cancelled { rick_computer_cancel(operation) }
                }
            }
        }

        func cancel() {
            state.withLockUnchecked {
                $0.cancelled = true
                if let operation = $0.operation { rick_computer_cancel(operation) }
            }
        }

        func finish() {
            state.withLockUnchecked {
                $0.finished = true
                if let operation = $0.operation { rick_computer_release(operation); $0.operation = nil }
            }
        }
    }
}
