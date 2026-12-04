import Foundation
import Observation

/// The first wait for a held lock, doubled up to the ceiling: the other process holds it for one write, a few milliseconds, so most waits end on the first or second try. Measured: no.
private let lockPollFloor: useconds_t = 1_000
private let lockPollCeiling: useconds_t = 16_000

/// A hand-editable JSON file mirrored into observable state.
/// An invalid edit keeps the last good value and sets `error`; the file itself is never overwritten while it is invalid.
/// A value of the wrong type that the decoder resets to its default keeps the file and sets `warning`.
@MainActor @Observable
public final class ConfigFile<Value: Equatable & Sendable> {
    public let url: URL
    public private(set) var value: Value
    public private(set) var error: String?
    public private(set) var warning: String?
    /// How long `update` waits for another process editing the same file before it goes ahead without the lock.
    @ObservationIgnored public var lockTimeout = RickLimits.Timeouts.configLock
    /// Runs when an edit outside the app changes the value.
    @ObservationIgnored public var onChange: ((Value) -> Void)?
    @ObservationIgnored private let decode: @Sendable (Data) throws -> Value
    @ObservationIgnored private let encode: @Sendable (Value) throws -> Data
    @ObservationIgnored private var watcher: FileWatcher?
    @ObservationIgnored private var listeners: [Int: AsyncStream<Void>.Continuation] = [:]
    @ObservationIgnored private var listenerCount = 0

    public init(url: URL, fallback: Value, decode: @escaping @Sendable (Data) throws -> Value, encode: @escaping @Sendable (Value) throws -> Data) {
        self.url = url; value = fallback; self.decode = decode; self.encode = encode
    }

    /// Yields after every change to `value`, made by `update` or by an edit outside the app. Changes that pile up before the reader looks count as one.
    public func changes() -> AsyncStream<Void> {
        let (stream, listener) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let id = listenerCount
        listenerCount += 1
        listeners[id] = listener
        listener.onTermination = { [weak self] _ in Task { @MainActor in self?.listeners[id] = nil } }
        return stream
    }

    private func announce() { for listener in listeners.values { listener.yield() } }

    public func start() {
        reload()
        if !FileManager.default.fileExists(atPath: url.path) {
            do { try write(value) } catch { RickLog.error("Could not create \(url.lastPathComponent): \(error.localizedDescription)") }
        }
        watcher = FileWatcher(url: url) { [weak self] in Task { @MainActor in self?.reload() } }
    }

    public func reload() {
        guard FileManager.default.fileExists(atPath: url.path) else { error = nil; warning = nil; return }
        do {
            let ignored = IgnoredKeys()
            let next = try IgnoredKeys.$current.withValue(ignored) { try decode(Data(contentsOf: url)) }
            error = nil
            warning = ignored.paths.isEmpty ? nil : "Ignored invalid values for: \(ignored.paths.joined(separator: ", ")); using defaults."
            if next != value { value = next; announce(); onChange?(next) }
        } catch {
            let message = "\(url.lastPathComponent) was not applied: \(Self.describe(error)). Rick is using the last valid version."
            if message != self.error { RickLog.error("\(url.lastPathComponent, privacy: .public) was not applied: \(Self.describe(error)). Rick is using the last valid version.") }
            self.error = message
        }
    }

    public func update(_ change: (inout Value) -> Void) throws {
        try locked {
            reload()
            if let error { throw ConfigFileError(errorDescription: error) }
            var next = value
            change(&next)
            try write(next)
        }
    }

    /// `update` for a caller that can wait: the lock wait, the read and the write all run off the main actor, so another process holding the lock never stalls the interface. `change` runs under the lock too.
    public func updateOffMain(_ change: @escaping @Sendable (inout Value) -> Void) async throws {
        let rewritten: (current: Value, next: Value)
        do { rewritten = try await Self.rewrite(url: url, base: value, timeout: lockTimeout, decode: decode, encode: encode, change: change) }
        catch let invalid as InvalidFile {
            if invalid.message != error { RickLog.error("\(url.lastPathComponent, privacy: .public) was not applied: \(invalid.detail). Rick is using the last valid version.") }
            error = invalid.message
            throw ConfigFileError(errorDescription: invalid.message)
        }
        // An edit made outside the app since the last look is adopted first, as `reload` would.
        if rewritten.current != value { value = rewritten.current; announce(); onChange?(rewritten.current) }
        error = nil
        let changed = rewritten.next != value
        value = rewritten.next
        warning = nil
        if changed { announce() }
    }

    private struct InvalidFile: Error {
        let detail: String
        let name: String
        var message: String { "\(name) was not applied: \(detail). Rick is using the last valid version." }
    }

    @concurrent private static func rewrite(url: URL, base: Value, timeout: Duration, decode: @Sendable (Data) throws -> Value, encode: @Sendable (Value) throws -> Data,
                                            change: @Sendable (inout Value) -> Void) async throws -> (current: Value, next: Value) {
        let name = url.lastPathComponent
        let fd = open(url.path + ".lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        defer { if fd >= 0 { close(fd) } }
        if fd < 0 {
            RickLog.error("Could not open the lock for \(name): \(String(cString: strerror(errno)))")
        } else {
            let waiting = Perf.begin(.configLock)
            let deadline = ContinuousClock.now + timeout
            var poll = lockPollFloor
            var gaveUp = false
            while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                guard errno == EWOULDBLOCK, ContinuousClock.now < deadline else { gaveUp = true; break }
                try? await Task.sleep(for: .microseconds(Int(poll)))
                poll = min(poll * 2, lockPollCeiling)
            }
            Perf.end(waiting, gaveUp ? "gave_up=1" : "")
            if gaveUp { RickLog.error("Could not lock \(name); editing without the lock") }
        }
        let current: Value
        if FileManager.default.fileExists(atPath: url.path) {
            do { current = try IgnoredKeys.$current.withValue(IgnoredKeys()) { try decode(Data(contentsOf: url)) } }
            catch { throw InvalidFile(detail: describe(error), name: name) }
        } else { current = base }
        var next = current
        change(&next)
        do {
            try encode(next).write(to: url, options: .atomic)
            // An atomic write replaces the file with a new one in the default mode, so owner-only is set again each time.
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch { throw DiskFull.mapped(error, saving: name) }
        return (current, next)
    }

    private func write(_ next: Value) throws {
        do {
            try encode(next).write(to: url, options: .atomic)
            // An atomic write replaces the file with a new one in the default mode, so owner-only is set again each time.
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch { throw DiskFull.mapped(error, saving: url.lastPathComponent) }
        let changed = next != value
        value = next
        warning = nil
        if changed { announce() }
    }

    /// Holds an advisory `flock` on a sibling `.lock` file so the CLI and the app do not lose each other's edit. If the lock cannot be taken in time, the edit goes ahead unlocked.
    private func locked<T>(_ body: () throws -> T) throws -> T {
        let fd = open(url.path + ".lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { RickLog.error("Could not open the lock for \(url.lastPathComponent): \(String(cString: strerror(errno)))"); return try body() }
        defer { close(fd) }
        let waiting = Perf.begin(.configLock)
        let deadline = ContinuousClock.now + lockTimeout
        var poll = lockPollFloor
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK, ContinuousClock.now < deadline else {
                Perf.end(waiting, "gave_up=1")
                RickLog.error("Could not lock \(url.lastPathComponent); editing without the lock")
                return try body()
            }
            usleep(poll)
            poll = min(poll * 2, lockPollCeiling)
        }
        Perf.end(waiting)
        return try body()
    }

    private nonisolated static func describe(_ error: any Error) -> String {
        let context: DecodingError.Context
        switch error as? DecodingError {
        case .typeMismatch(_, let c), .valueNotFound(_, let c), .keyNotFound(_, let c), .dataCorrupted(let c): context = c
        default: return error.localizedDescription
        }
        let detail = ((context.underlyingError as NSError?)?.userInfo[NSDebugDescriptionErrorKey] as? String) ?? context.debugDescription
        let path = context.codingPath.map(\.stringValue).joined(separator: ".")
        return path.isEmpty ? detail : "\(path): \(detail)"
    }
}

struct ConfigFileError: LocalizedError { let errorDescription: String? }
