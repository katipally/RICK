import Foundation
import os

/// `os.Logger` plus an append-only file at `logs/rick.log`, rotated to `rick.log.1` past 5 MB.
public enum RickLog {
    private static let logger = Logger(subsystem: "com.rick.app", category: "app")
    private static let file = OSAllocatedUnfairLock<URL?>(initialState: nil)
    static let rotationLimit = 5_000_000

    public static func use(file url: URL) { file.withLock { $0 = url } }
    public static func info(_ message: String) { write("INFO", message); logger.info("\(message, privacy: .public)") }
    public static func error(_ message: String) { write("ERROR", message); logger.error("\(message, privacy: .public)") }

    private static func write(_ level: String, _ message: String) {
        let line = "\(Date.now.formatted(.iso8601)) \(level) \(message)\n"
        file.withLock { if let url = $0 { append(line, to: url, limit: rotationLimit) } }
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
