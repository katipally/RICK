import Foundation
import os
import RChat

/// Resume is an explicit application command, not a prompt that a parent model
/// might reinterpret as a new task. It still streams the shared tool trace.
final class CheckpointResumeModel: ChatModel, Sendable {
    private let trace: ToolTrace
    private let resume: @MainActor @Sendable () async throws -> String
    private let work = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    init(trace: ToolTrace, resume: @escaping @MainActor @Sendable () async throws -> String) {
        self.trace = trace; self.resume = resume
    }
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let subscription = trace.subscribe { continuation.yield(.toolStep($0)) }
            let task = Task {
                defer { trace.unsubscribe(subscription) }
                do {
                    try Task.checkCancellation()
                    let report = try await resume()
                    try Task.checkCancellation()
                    continuation.yield(.textSnapshot(report))
                    continuation.yield(.stop(.endTurn))
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            work.withLock { $0 = task }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    func finished() async { await work.withLock { $0 }?.value }
}
