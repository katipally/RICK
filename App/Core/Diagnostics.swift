import Foundation
import MetricKit
import RHome

/// Keeps the crash, hang and CPU or disk-write reports macOS hands to Rick through MetricKit as JSON files under `~/.rick/logs/diagnostics`.
/// They are written and read on this Mac only. Nothing here touches the network; `report(home:)` builds text the person reviews and sends themselves.
@MainActor
enum Diagnostics {
    private static var listener: Task<Void, Never>?

    /// Where "Send diagnostics" addresses its mail draft. OWNER: replace this placeholder with the real support address before release; scripts/release.sh refuses to build while it is here.
    nonisolated static let reportAddress = "FILL-BEFORE-RELEASE@example.invalid"
    nonisolated private static let reportCount = 3
    nonisolated private static let logLines = 300
    nonisolated private static let logTailBytes: UInt64 = 256 * 1024

    /// Starts listening for reports. Call once at launch; later calls do nothing. Does nothing under test.
    static func start(home: RickHome) {
        guard listener == nil, !TestRun.isActive else { return }
        let reports = DiagnosticReports(directory: home.diagnostics)
        let manager = MetricManager()
        listener = Task.detached(priority: .utility) {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            for await report in manager.diagnosticReports {
                do {
                    try reports.save(encoder.encode(report))
                    RickLog.notice("Saved a diagnostic report")
                } catch { RickLog.error("Could not save a diagnostic report: \(error.localizedDescription)") }
            }
        }
    }

    /// Version, system, the newest crash and hang reports and the end of `rick.log`, redacted. Reads only those files: never chats, memory or transcripts.
    nonisolated static func report(home: RickHome) throws -> String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = "\(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))"
        var parts = ["Rick \(version)", "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)", "Model \(hardwareModel())", ""]
        let files = DiagnosticReports(directory: home.diagnostics).files().prefix(reportCount)
        parts.append(files.isEmpty ? "No crash or hang reports." : "Newest \(files.count) crash and hang reports:")
        for file in files {
            let json = try String(contentsOf: file, encoding: .utf8)
            parts += ["", "== \(file.lastPathComponent)", json]
        }
        let log = try logTail(home.logFile)
        parts += ["", "== End of rick.log", log]
        return redact(parts.joined(separator: "\n"), home: home)
    }

    /// One saved crash or hang report, redacted like `report(home:)`, for the review screen.
    nonisolated static func report(file: URL, home: RickHome) throws -> String {
        redact(try String(contentsOf: file, encoding: .utf8), home: home)
    }

    nonisolated private static func hardwareModel() -> String {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &bytes, &size, nil, 0) == 0 else { return "unknown" }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }

    /// The last `logLines` lines, reading at most `logTailBytes` from the end so a 5 MB log costs the same as a small one.
    nonisolated private static func logTail(_ url: URL) throws -> String {
        guard FileManager.default.fileExists(atPath: url.path) else { return "No log file yet." }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        let start = size > logTailBytes ? size - logTailBytes : 0
        try handle.seek(toOffset: start)
        var lines = String(decoding: try handle.readToEnd() ?? Data(), as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        if start > 0, !lines.isEmpty { lines.removeFirst() }  // a partial line where the read began
        return lines.suffix(logLines).joined(separator: "\n")
    }

    /// Each pattern and what replaces it, applied in order. Rick's own files, then other paths, go first so a later pattern never sees a user name.
    nonisolated private static let redactions: [(pattern: String, replacement: String)] = [
        // A path in a home folder loses its folders and its file name. Quoted, it ends at the closing quote, so a name with spaces goes whole; otherwise at the next space.
        (#"(?<=["'])(?:file://)?/Users/[^/"'\n<>]+/[^"'\n<>]*"#, "~/…/<name>"),
        (#"(?:file://)?/Users/[^/\s"'<>]+/[^\s"'<>]*"#, "~/…/<name>"),
        (#"(?:file://)?/Users/[^/\s"'<>]+"#, "~"),
        // A URL keeps its scheme, host and path; query, fragment and credentials go.
        (#"([a-zA-Z][a-zA-Z0-9+.-]*://)(?:[^/\s"'<>@]*@)?([^\s"'<>?#]*)(?:[?#][^\s"'<>]*)?"#, "$1$2"),
        (#"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]+"#, "$1 <redacted>"),
        (#"(?i)((?:api[_-]?key|token|secret|password|authorization|cookie)["']?\s*[:=]\s*["']?)[^\s"',}]+"#, "$1<redacted>"),
        // Telegram bot tokens, then chat and user ids.
        (#"\b\d{6,12}:[A-Za-z0-9_-]{30,}\b"#, "<redacted>"),
        (#"(?i)((?:chat|user|owner|from)[_ ]?(?:id)?["']?\s*[:=]?\s*)-?\d{5,}"#, "$1<redacted>"),
        (#"(?i)\b(?:sk|pk|rk|tvly)-[A-Za-z0-9_-]{12,}"#, "<redacted>"),
        (#"\b(?:AIza[0-9A-Za-z_-]{20,}|gh[pousr]_[A-Za-z0-9]{20,}|xox[abprs]-[A-Za-z0-9-]{10,})"#, "<redacted>"),
        // Any other long unbroken token. UUIDs keep their dashes and paths their slashes, so crash reports stay readable.
        (#"(?<![A-Za-z0-9])[A-Za-z0-9_]{40,}"#, "<redacted>"),
        (#"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, "<email>"),
    ]

    /// O(n · p) for n characters and the p patterns above. ICU, not Swift `Regex`, so the lookbehind is supported and `$1` is a native template.
    /// Files under `home` are Rick's own and keep their names.
    nonisolated static func redact(_ text: String, home: RickHome = .resolved()) -> String {
        // A home folder outside /Users goes through the path patterns too.
        var text = text.replacingOccurrences(of: NSHomeDirectory(), with: "/Users/home")
        let own = home.root.path.replacingOccurrences(of: NSHomeDirectory(), with: "/Users/home")
        let ownFiles: (pattern: String, replacement: String) = (#"(?:file://)?"# + NSRegularExpression.escapedPattern(for: own) + #"(?:/[^\s"'<>]*)?/([^/\s"'<>]*)"#, "~/…/$1")
        for (pattern, replacement) in [ownFiles] + redactions {
            let regex = try! NSRegularExpression(pattern: pattern)
            text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: replacement)
        }
        // The account name wherever else it shows, such as in a volume or host name.
        return NSUserName().count > 2 ? text.replacingOccurrences(of: NSUserName(), with: "<user>") : text
    }
}
