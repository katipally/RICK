import Foundation
import os

/// `os.Logger` plus an append-only file at `logs/rick.log`, rotated to `rick.log.1` past 5 MB.
/// Each message is filed under the module that logged it (`RChat`, `REngine`, ...) as its os category.
public enum RickLog {
    /// The one subsystem for every logger and signposter in the app.
    public static let subsystem = "com.rick.app"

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
    private static let file = OSAllocatedUnfairLock<URL?>(initialState: nil)
    static let rotationLimit = 5_000_000
    private static let recentErrorLimit = 20
    private static let recentErrors = OSAllocatedUnfairLock(initialState: (logged: 0, lines: [String]()))

    public static func use(file url: URL) { file.withLock { $0 = url } }

    /// How many errors and faults have been logged so far. Take it before an operation, then pass it to `errors(since:)` to read what the operation logged.
    public static var errorCount: Int { recentErrors.withLock { $0.logged } }
    /// The error and fault lines logged after `count` was taken, oldest first. Only the newest 20 are kept, so a flood shows its tail.
    public static func errors(since count: Int) -> [String] {
        recentErrors.withLock { state in Array(state.lines.suffix(max(min(state.logged - count, state.lines.count), 0))) }
    }
    /// Detail for tracing a problem; kept out of the way of the levels below.
    public static func debug(_ message: @autoclosure () -> String, from source: StaticString = #fileID) { write(.debug, message(), source) }
    /// What happened in the normal course of things.
    public static func info(_ message: String, from source: StaticString = #fileID) { write(.info, message, source) }
    /// A change worth finding later, such as data moved or a setting applied, but not a problem.
    public static func notice(_ message: String, from source: StaticString = #fileID) { write(.notice, message, source) }
    /// Something failed and Rick carried on.
    public static func error(_ message: String, from source: StaticString = #fileID) { write(.error, message, source) }
    /// Something failed that Rick relies on to be safe or whole, such as the audit trail.
    public static func fault(_ message: String, from source: StaticString = #fileID) { write(.fault, message, source) }

    private static func write(_ level: Level, _ message: String, _ source: StaticString) {
        let category = String(source.description.prefix { $0 != "/" })
        let logger = loggers.withLock { cache -> Logger in
            if let known = cache[category] { return known }
            let made = Logger(subsystem: subsystem, category: category)
            cache[category] = made
            return made
        }
        logger.log(level: level.type, "\(message, privacy: .public)")
        let line = "\(Date.now.formatted(.iso8601)) \(level.rawValue) \(message)\n"
        file.withLock { if let url = $0 { append(line, to: url, limit: rotationLimit) } }
        if level == .error || level == .fault {
            recentErrors.withLock { state in
                state.logged += 1
                state.lines.append(line.trimmingCharacters(in: .newlines))
                if state.lines.count > recentErrorLimit { state.lines.removeFirst() }
            }
        }
    }

    static func append(_ line: String, to url: URL, limit: Int) {
        let fm = FileManager.default
        let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        if size > limit {
            let previous = url.appendingPathExtension("1")
            try? fm.removeItem(at: previous)
            try? fm.moveItem(at: url, to: previous)
        }
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(line.utf8))
    }
}
