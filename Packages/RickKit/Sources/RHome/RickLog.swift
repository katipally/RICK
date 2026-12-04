import Foundation
import os

/// `os.Logger` plus an append-only file at `logs/rick.log`, rotated to `rick.log.1` past 5 MB. Interpolated text is private unless marked public (see `Message`).
/// File lines are batched and written every 200 ms; an error is queued to write at once and a fault, `flush()` and a normal exit wait for the write, so a hard crash loses at most 200 ms of lower levels (os.Logger still has them).
/// Each message is filed under the module that logged it (`RChat`, `REngine`, ...) as its os category.
public enum RickLog {
    /// The one subsystem for every logger and signposter in the app.
    public static let subsystem = "com.katipally.rick"

    private enum Level: String {
        case debug = "DEBUG", info = "INFO", notice = "NOTICE", error = "ERROR", fault = "FAULT"
        var type: OSLogType {
            switch self {
            case .debug: .debug
            case .info: .info
            case .notice: .default
            case .error: .error
            case .fault: .fault
            }
        }
    }

    private static let loggers = OSAllocatedUnfairLock<[String: Logger]>(initialState: [:])
    private static let sink = OSAllocatedUnfairLock<Sink?>(initialState: nil)
    static let rotationLimit = 5_000_000
    private static let exitHook: Void = { _ = atexit { RickLog.flush() } }()
    private static let recentErrorLimit = 20
    private static let recentErrors = OSAllocatedUnfairLock(initialState: (logged: 0, lines: [String]()))

    public static func use(file url: URL) {
        _ = exitHook
        sink.withLock { $0?.flush(); $0 = Sink(url: url, limit: rotationLimit) }
    }

    /// Writes every pending line to the file now. Runs by itself at normal exit; call it before reading the file back.
    public static func flush() { sink.withLock { $0 }?.flush() }

    /// How many errors and faults have been logged so far. Take it before an operation, then pass it to `errors(since:)` to read what the operation logged.
    public static var errorCount: Int { recentErrors.withLock { $0.logged } }
    /// The error and fault lines logged after `count` was taken, oldest first. Only the newest 20 are kept, so a flood shows its tail.
    public static func errors(since count: Int) -> [String] {
        recentErrors.withLock { state in Array(state.lines.suffix(max(min(state.logged - count, state.lines.count), 0))) }
    }
    /// Detail for tracing a problem; kept out of the way of the levels below.
    public static func debug(_ message: @autoclosure () -> Message, from source: StaticString = #fileID) { write(.debug, message().text, source) }
    /// What happened in the normal course of things.
    public static func info(_ message: Message, from source: StaticString = #fileID) { write(.info, message.text, source) }
    /// A change worth finding later, such as data moved or a setting applied, but not a problem.
    public static func notice(_ message: Message, from source: StaticString = #fileID) { write(.notice, message.text, source) }
    /// Something failed and Rick carried on.
    public static func error(_ message: Message, from source: StaticString = #fileID) { write(.error, message.text, source) }
    /// Something failed that Rick relies on to be safe or whole, such as the audit trail.
    public static func fault(_ message: Message, from source: StaticString = #fileID) { write(.fault, message.text, source) }

    // A message already built as a `String` cannot say which of its parts are safe, so all of it is private. Write it as a literal instead.
    @_disfavoredOverload public static func debug(_ message: @autoclosure () -> String, from source: StaticString = #fileID) { write(.debug, redacted, source) }
    @_disfavoredOverload public static func info(_ message: String, from source: StaticString = #fileID) { write(.info, redacted, source) }
    @_disfavoredOverload public static func notice(_ message: String, from source: StaticString = #fileID) { write(.notice, redacted, source) }
    @_disfavoredOverload public static func error(_ message: String, from source: StaticString = #fileID) { write(.error, redacted, source) }
    @_disfavoredOverload public static func fault(_ message: String, from source: StaticString = #fileID) { write(.fault, redacted, source) }

    static let redacted = "<private>"

    /// Who may read an interpolated value.
    public enum Privacy: Sendable { case `public`, `private` }

    /// One log line. As with `os.Logger`, interpolated numbers and booleans are shown and every other value is `<private>`, in the system log and the file alike,
    /// unless it is marked `privacy: .public`. A public URL loses its query, fragment and credentials.
    public struct Message: ExpressibleByStringInterpolation, Sendable {
        public struct StringInterpolation: StringInterpolationProtocol {
            var text = ""
            public init(literalCapacity: Int, interpolationCount: Int) { text.reserveCapacity(literalCapacity) }
            public mutating func appendLiteral(_ literal: String) { text += literal }
            public mutating func appendInterpolation<T>(_ value: T, privacy: Privacy = .private) {
                text += privacy == .private ? RickLog.redacted : (value as? URL).map(RickLog.stripped) ?? String(describing: value)
            }
            public mutating func appendInterpolation<T: BinaryInteger>(_ value: T, privacy: Privacy = .public) { text += privacy == .private ? RickLog.redacted : String(value) }
            public mutating func appendInterpolation<T: BinaryFloatingPoint>(_ value: T, privacy: Privacy = .public) { text += privacy == .private ? RickLog.redacted : String(describing: value) }
            public mutating func appendInterpolation(_ value: Bool, privacy: Privacy = .public) { text += privacy == .private ? RickLog.redacted : String(value) }
        }

        let text: String
        public init(stringLiteral value: String) { text = value }
        public init(stringInterpolation: StringInterpolation) { text = stringInterpolation.text }
    }

    /// An error's type, domain and code, which hold no content and so may be logged `privacy: .public` beside its private description.
    public static func kind(_ error: any Error) -> String {
        let bridged = error as NSError
        // The runtime reports every Foundation error that wraps an NSError as `NSError`, so its Swift type is read by cast.
        let type: Any.Type = switch error {
        case is URLError: URLError.self
        case is CocoaError: CocoaError.self
        case is POSIXError: POSIXError.self
        default: Swift.type(of: error)
        }
        return "\(type) \(bridged.domain) \(bridged.code)"
    }

    /// Scheme, host, port and path only: a query or fragment often carries a token, and a URL can carry a password.
    static func stripped(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return redacted }
        (parts.user, parts.password, parts.query, parts.fragment) = (nil, nil, nil, nil)
        return parts.string ?? redacted
    }

    private static func write(_ level: Level, _ message: String, _ source: StaticString) {
        let category = String(source.description.prefix { $0 != "/" })
        let logger = loggers.withLock { cache -> Logger in
            if let known = cache[category] { return known }
            let made = Logger(subsystem: subsystem, category: category)
            cache[category] = made
            return made
        }
        // Private values were already replaced, so what is left is safe to show.
        logger.log(level: level.type, "\(message, privacy: .public)")
        let file = sink.withLock { $0 }
        let now = Date.now
        guard level == .error || level == .fault else { file?.append(level.rawValue, message, at: now); return }
        file?.appendNow(level.rawValue, message, at: now, waiting: level == .fault)
        recentErrors.withLock { state in
            state.logged += 1
            state.lines.append(Sink.line(level.rawValue, message, at: now).trimmingCharacters(in: .newlines))
            if state.lines.count > recentErrorLimit { state.lines.removeFirst() }
        }
    }

    /// The open log file. It is opened once and kept, with all state on one serial queue; `O_APPEND` keeps another process's writes whole.
    /// A flush is one `write` plus one `fstat` and one `stat`, which notice a rotation or removal made by someone else. O(1) amortized per line.
    final class Sink: @unchecked Sendable {  // every stored property is touched only on `queue`
        private let queue = DispatchQueue(label: "com.katipally.rick.log", qos: .utility)
        private let url: URL
        private let limit: Int
        private var fd: Int32 = -1
        private var pending = [UInt8]()
        private var flushArmed = false
        /// Set after one notice that the disk is full, so a full disk costs one os log line instead of one per message.
        private var diskFullNoticed = false
        private static let flushDelay = DispatchTimeInterval.milliseconds(200)
        private static let style = Date.ISO8601FormatStyle()

        init(url: URL, limit: Int) { self.url = url; self.limit = limit }

        deinit { if fd >= 0 { close(fd) } }

        static func line(_ level: String, _ message: String, at date: Date) -> String { "\(date.formatted(style)) \(level) \(message)" }

        /// Queues a line for the next batch.
        func append(_ level: String, _ message: String, at date: Date) {
            queue.async { [self] in
                pending.append(contentsOf: (Self.line(level, message, at: date) + "\n").utf8)
                guard !flushArmed else { return }
                flushArmed = true
                queue.asyncAfter(deadline: .now() + Self.flushDelay) { [self] in flushPending() }
            }
        }

        /// Writes the line and everything queued before it. A fault waits for it, since the process may be about to die; an error is written behind the caller in order.
        func appendNow(_ level: String, _ message: String, at date: Date, waiting: Bool = true) {
            let write: @Sendable () -> Void = { [self] in
                pending.append(contentsOf: (Self.line(level, message, at: date) + "\n").utf8)
                flushPending()
            }
            if waiting { queue.sync(execute: write) } else { queue.async(execute: write) }
        }

        func flush() { queue.sync { flushPending() } }

        private func flushPending() {
            flushArmed = false
            guard !pending.isEmpty else { return }
            defer { pending.removeAll(keepingCapacity: true) }
            guard openCurrent() else { return }
            var offset = 0
            while offset < pending.count {
                let written = pending[offset...].withUnsafeBytes { Foundation.write(fd, $0.baseAddress, $0.count) }
                if written >= 0 { offset += written; continue }
                if errno == EINTR { continue }
                if errno == ENOSPC {
                    if !diskFullNoticed {
                        diskFullNoticed = true
                        Logger(subsystem: RickLog.subsystem, category: "RHome").error("Disk is full: log lines are being dropped until space is freed")
                    }
                } else { close(fd); fd = -1 }
                return
            }
            diskFullNoticed = false
        }

        /// Makes `fd` the file at `url`: reopened when another process moved or removed it, and rotated when it is over the limit.
        private func openCurrent() -> Bool {
            var mine = stat(), onDisk = stat()
            if fd >= 0 {
                if fstat(fd, &mine) == 0, stat(url.path, &onDisk) == 0, mine.st_ino == onDisk.st_ino {
                    if mine.st_size <= limit { return true }
                    let previous = url.appendingPathExtension("1")
                    try? FileManager.default.removeItem(at: previous)
                    try? FileManager.default.moveItem(at: url, to: previous)
                }
                close(fd)
            }
            fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
            return fd >= 0
        }
    }
}
