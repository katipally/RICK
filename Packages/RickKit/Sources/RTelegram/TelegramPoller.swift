import Foundation
import Network
import RHome

/// 1 second, doubled after every failure up to 30.
public struct TelegramBackoff: Sendable, Equatable {
    public static let floor = 1, ceiling = 30
    public private(set) var seconds = Self.floor
    public init() {}
    /// The wait for this failure; the next failure waits twice as long.
    public mutating func next() -> Int { defer { seconds = min(seconds * 2, Self.ceiling) }; return seconds }
    public mutating func reset() { seconds = Self.floor }
}

/// Long-polls `getUpdates` and hands each update to `handle` in order, one at a time. `handle` must return quickly (start work, never wait for it), so a stop or an approval answer is never queued behind a running turn.
/// An update is confirmed only once `handle` returned, and its offset is saved then, so a quit mid-message replays it. An update below the offset is a duplicate and is dropped.
public actor TelegramPoller {
    public enum State: Equatable, Sendable { case connecting, connected, offline, conflict, revoked }

    private let client: TelegramClient
    private var offset: Int?
    private let saveOffset: @Sendable (Int) async -> Void
    private let handle: @Sendable (TelegramUpdate) async -> Void
    private let report: @Sendable (State) -> Void
    private let sleep: @Sendable (Duration) async throws -> Void
    private let pathOnline: @Sendable () async -> Bool?
    private var task: Task<Void, Never>?
    private var backoff = TelegramBackoff()
    /// How long an offline poller waits for the network before trying anyway.
    private static let offlineFallback = Duration.seconds(300)

    /// A nil `offset` is a first start: whatever waits is old, so the loop begins after the newest update.
    public init(client: TelegramClient, offset: Int?, saveOffset: @escaping @Sendable (Int) async -> Void, handle: @escaping @Sendable (TelegramUpdate) async -> Void,
                report: @escaping @Sendable (State) -> Void = { _ in }, sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                pathOnline: @escaping @Sendable () async -> Bool? = TelegramPoller.networkPath) {
        self.client = client; self.offset = offset; self.saveOffset = saveOffset; self.handle = handle; self.report = report; self.sleep = sleep; self.pathOnline = pathOnline
    }

    public func start() {
        guard task == nil else { return }
        report(.connecting)
        task = Task { await loop() }
    }

    public func stop() { task?.cancel(); task = nil }

    /// A long poll that was open when the Mac slept is dead without knowing it, so wake ends it and starts a fresh one with no wait.
    public func rearm() {
        guard task != nil else { return }
        stop()
        backoff.reset()
        start()
    }

    func loop() async {
        while !Task.isCancelled {
            do {
                if offset == nil { offset = try await client.latestUpdateID().map { $0 + 1 } ?? 0; await saveOffset(offset ?? 0) }
                let updates = try await client.getUpdates(offset: offset)
                backoff.reset()
                report(.connected)
                for update in updates where update.updateId >= (offset ?? 0) {
                    offset = update.updateId + 1
                    await handle(update)
                    await saveOffset(update.updateId + 1)
                }
            } catch is CancellationError {
                return
            } catch let error as TelegramError {
                guard await settle(error) else { return }
            } catch {
                report(.offline)
                guard await waitOffline() else { return }
            }
        }
    }

    /// False when the loop should end.
    private func settle(_ error: TelegramError) async -> Bool {
        switch error {
        case .api(401, _, _), .api(404, _, _):
            report(.revoked)
            return false
        case .api(409, _, _):
            report(.conflict)
            _ = try? await client.deleteWebhook()
            return await wait(backoff.next())
        case .api(429, _, let retry):
            return await wait(max(retry ?? 1, backoff.next()))
        case .network:
            report(.offline)
            return await waitOffline()
        case .api, .malformed:
            return await wait(backoff.next())
        }
    }

    /// With no network path, waits for one instead of retrying blind; otherwise the failure was not the network and the usual backoff applies.
    private func waitOffline() async -> Bool {
        switch await pathOnline() {
        case true: return await wait(backoff.next())
        case false: backoff.reset()
        case nil: break
        }
        return !Task.isCancelled
    }

    /// The first path status when it is already satisfied, else the first satisfied one (false); nil after `offlineFallback` with no network.
    @Sendable public static func networkPath() async -> Bool? {
        let (paths, out) = AsyncStream.makeStream(of: Bool.self)
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { out.yield($0.status == .satisfied) }
        monitor.start(queue: .global(qos: .utility))
        let fallback = Task { try? await Task.sleep(for: offlineFallback); out.finish() }
        defer { monitor.cancel(); fallback.cancel() }
        var first = true
        for await online in paths {
            if first && online { return true }
            first = false
            if online { return false }
        }
        return nil
    }

    private func wait(_ seconds: Int) async -> Bool {
        do { try await sleep(.seconds(seconds)) } catch { return false }
        return !Task.isCancelled
    }
}
