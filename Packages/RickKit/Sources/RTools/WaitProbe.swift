import CoreGraphics
import Darwin
import Foundation
import RHome
import RToolsCore

/// What a task is waiting for. Every kind is decided in code: no model runs between setting a wait and its firing.
public struct WaitSpec: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case fileExists, fileChanged, urlContains, processExit, screenUnlocked }
    public var kind: Kind
    public var path: String?
    public var url: String?
    public var text: String?
    public var pid: Int32?
    /// When the process started, so a new process that reuses the number does not count as the old one still running.
    public var started: Int64?
    /// What the file looked like when the wait was set.
    public var baseline: String?

    public init(kind: Kind, path: String? = nil, url: String? = nil, text: String? = nil, pid: Int32? = nil, started: Int64? = nil, baseline: String? = nil) {
        self.kind = kind; self.path = path; self.url = url; self.text = text; self.pid = pid; self.started = started; self.baseline = baseline
    }
}

public struct WaitProbe: Sendable {
    public enum Result: Equatable, Sendable {
        case met(String)
        case pending
        /// The target cannot be read now. The caller checks less often and tries again.
        case unreachable(String)
    }

    public static let urlEvery = 60, localEvery = 5
    let fetcher: any Fetching

    public init(fetcher: any Fetching = LiveFetcher()) { self.fetcher = fetcher }

    /// Seconds between checks of a kind: local checks are cheap, a web page is polite.
    public static func interval(_ kind: WaitSpec.Kind) -> Int { kind == .urlContains ? urlEvery : localEvery }

    public func check(_ spec: WaitSpec) async -> Result {
        switch spec.kind {
        case .fileExists:
            let path = spec.path ?? ""
            return FileManager.default.fileExists(atPath: path) ? .met("\(Self.shown(path)) now exists.") : .pending
        case .fileChanged:
            let path = spec.path ?? ""
            return FileFingerprint.of(path) != spec.baseline ? .met("\(Self.shown(path)) changed.") : .pending
        case .processExit:
            guard let pid = spec.pid else { return .met("No process was named.") }
            return Self.startTime(of: pid) == spec.started ? .pending : .met("Process \(pid) has exited.")
        case .screenUnlocked:
            return Self.screenLocked ? .pending : .met("The screen is unlocked.")
        case .urlContains:
            guard let text = spec.text, let url = spec.url.flatMap(URL.init(string:)), WebGuard.allows(url) else { return .unreachable("The address is not a public web page.") }
            do {
                let page = try await LiveFetcher.$judgeRedirect.withValue({ "It moved to \($0), a site the wait was not approved for." }) { try await fetcher.fetch(url, maxBytes: WebTool.pageBytes) }
                guard page.status < 300 else { return .unreachable("The site answered HTTP \(page.status).") }
                let type = page.contentType.lowercased()
                let raw = WebTool.decode(page.data, contentType: page.contentType)
                let readable = type.contains("html") || type.isEmpty ? HTMLText.plain(raw).text : raw
                return readable.localizedCaseInsensitiveContains(text) ? .met("The page at \(url.host() ?? url.absoluteString) now contains \"\(text)\".") : .pending
            } catch is CancellationError { return .pending } catch { return .unreachable(error.localizedDescription) }
        }
    }

    /// The login session's lock flag. Absent means unlocked.
    static var screenLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    /// Start time of a running process in epoch seconds, or nil when no such process runs.
    public static func startTime(of pid: Int32) -> Int64? {
        var info = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) == Int32(MemoryLayout<proc_bsdinfo>.size) else { return nil }
        return Int64(info.pbi_start_tvsec)
    }

    static func shown(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }
}
