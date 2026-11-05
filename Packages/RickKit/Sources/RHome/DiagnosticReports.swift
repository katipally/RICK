import Foundation

/// Crash, hang and resource reports kept as JSON files under `logs/diagnostics`. Only the newest `keep` stay; nothing is uploaded.
public struct DiagnosticReports: Sendable {
    public let directory: URL
    public let keep: Int

    public init(directory: URL, keep: Int = 20) {
        self.directory = directory
        self.keep = max(keep, 1)
    }

    /// Writes `data` as `<time>.json`, then drops the oldest files beyond `keep`. Returns the new file.
    @discardableResult
    public func save(_ data: Data, at date: Date = .now) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let stamp = date.formatted(.iso8601).replacingOccurrences(of: ":", with: "-")
        var url = directory.appendingPathComponent(stamp + ".json")
        var attempt = 1
        while fm.fileExists(atPath: url.path) {
            attempt += 1
            url = directory.appendingPathComponent("\(stamp)-\(attempt).json")
        }
        try data.write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        for old in files().dropFirst(keep) { try? fm.removeItem(at: old) }
        return url
    }

    /// Newest first. O(n log n) over the few files kept.
    public func files() -> [URL] {
        let listed = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let dated = listed.filter { $0.pathExtension == "json" }.map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) }
        return dated.sorted { ($0.1, $0.0.lastPathComponent) > ($1.1, $1.0.lastPathComponent) }.map(\.0)
    }
}
