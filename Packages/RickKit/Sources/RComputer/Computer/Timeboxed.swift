import Foundation
import RChat
import RHome
import ScreenCaptureKit
import os

/// Runs `work` and gives up after `limit`, for calls that can hang in another process and ignore cancellation. A result that arrives after the
/// timeout, or after the caller was cancelled, is dropped; `work` is cancelled but may run on until it returns. Throws `SoftFailure(message)` on timeout.
func timeboxed<T: Sendable>(_ limit: Duration, message: String, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
    let settled = OSAllocatedUnfairLock(initialState: false)
    let tasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, any Error>) in
            @Sendable func settle(_ result: Result<T, any Error>) {
                guard settled.withLock({ let first = !$0; $0 = true; return first }) else { return }
                tasks.withLock { $0.forEach { $0.cancel() } }
                continuation.resume(with: result)
            }
            let started = [
                Task { do { settle(.success(try await work())) } catch { settle(.failure(error)) } },
                Task { do { try await Task.sleep(for: limit); settle(.failure(SoftFailure(message))) } catch { settle(.failure(CancellationError())) } }
            ]
            tasks.withLock { $0 = started }
            if Task.isCancelled || settled.withLock({ $0 }) { started.forEach { $0.cancel() } }
        }
    } onCancel: {
        tasks.withLock { $0.forEach { $0.cancel() } }
    }
}

enum ScreenshotTimeout {
    static let limit = Duration.seconds(10)
    static let message = "The screenshot did not finish in time. The window may be busy or on a sleeping display; try again."

    static func captureImage(_ filter: sending SCContentFilter, _ config: sending SCStreamConfiguration) async throws -> CGImage {
        let span = Perf.begin(.computerCapture)
        defer { Perf.end(span) }
        nonisolated(unsafe) let filter = filter
        nonisolated(unsafe) let config = config
        return try await timeboxed(limit, message: message) { Captured(image: try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)) }.image
    }

    /// The image is read-only once ScreenCaptureKit hands it over.
    private struct Captured: @unchecked Sendable { let image: CGImage }
}
