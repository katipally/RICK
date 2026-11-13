import Foundation
import os

/// Keeps a view's data current from change notifications instead of a timer.
enum ChangeFeed {
    /// The quiet time after the first change of a burst before the view reads again: a task logs many events in a row, and one read covers them all. Measured: no.
    static let settle = Duration.milliseconds(400)

    /// Reads once now, then once after each burst of `names`: a change that lands before a read starts is covered by it, and one that lands during it costs one more. `fallback` adds a slow read for a view
    /// whose source only partly announces its changes. Runs until cancelled, so it belongs in `.task`.
    @MainActor
    static func follow(_ names: [Notification.Name], in center: NotificationCenter = .default, fallback: Duration? = nil, refresh: @MainActor () async -> Void) async {
        let (changes, signal) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let dirty = OSAllocatedUnfairLock(initialState: false)
        let mark: @Sendable () -> Void = { dirty.withLock { $0 = true }; signal.yield() }
        let observers = names.map { center.addObserver(forName: $0, object: nil, queue: nil) { _ in mark() } }
        let ticker = fallback.map { period in
            Task { while !Task.isCancelled { try? await Task.sleep(for: period, tolerance: period / 5); mark() } }
        }
        defer {
            observers.forEach(center.removeObserver)
            ticker?.cancel()
            signal.finish()
        }
        await refresh()
        for await _ in changes {
            try? await Task.sleep(for: settle)
            guard !Task.isCancelled else { return }
            if dirty.withLock({ let was = $0; $0 = false; return was }) { await refresh() }
        }
    }
}
