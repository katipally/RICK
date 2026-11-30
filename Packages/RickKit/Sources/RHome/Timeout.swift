/// Runs `work` and returns its result, or nil if `limit` passes first. The work is cancelled on timeout but not awaited, because cloud calls may ignore cancellation and would hold a task group open.
public func withTimeout<T: Sendable>(_ limit: Duration, _ work: @escaping @Sendable () async -> T) async -> T? {
    let (first, results) = AsyncStream.makeStream(of: T?.self)
    let worker = Task { results.yield(await work()) }
    let timer = Task { try? await Task.sleep(for: limit); results.yield(nil) }
    defer { worker.cancel(); timer.cancel() }
    for await result in first { return result }
    return nil
}
