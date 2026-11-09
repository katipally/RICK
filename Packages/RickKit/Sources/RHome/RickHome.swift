import Foundation

/// Every on-disk location Rick uses lives under one folder, `~/.rick` unless `RICK_HOME` overrides it.
public struct RickHome: Sendable, Equatable {
    public static let databaseName = "rick.sqlite"
    public let root: URL

    public init(root: URL) { self.root = root }

    public static func resolved(environment: [String: String] = ProcessInfo.processInfo.environment) -> RickHome {
        if let override = environment["RICK_HOME"], !override.isEmpty {
            return RickHome(root: URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true))
        }
        return RickHome(root: URL.homeDirectory.appendingPathComponent(".rick", isDirectory: true))
    }

    /// Pre-`~/.rick` location, read only by the one-time migration.
    public static var legacyDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Rick", isDirectory: true)
    }

    public var settings: URL { root.appendingPathComponent("settings.json") }
    public var mcp: URL { root.appendingPathComponent("mcp.json") }
    public var skills: URL { root.appendingPathComponent("skills", isDirectory: true) }
    public var memory: URL { root.appendingPathComponent("memory", isDirectory: true) }
    public var models: URL { root.appendingPathComponent("models", isDirectory: true) }
    public var logs: URL { root.appendingPathComponent("logs", isDirectory: true) }
    public var data: URL { root.appendingPathComponent("data", isDirectory: true) }
    public var history: URL { root.appendingPathComponent("history", isDirectory: true) }
    public var attachments: URL { data.appendingPathComponent("attachments", isDirectory: true) }
    /// Rick's own browser profiles. Holds login copies when the user allows them, so it stays out of backups.
    public var browser: URL { root.appendingPathComponent("browser", isDirectory: true) }
    /// Prior state of Rick's changes, kept so `rick undo` can reverse them.
    public var undo: URL { root.appendingPathComponent("undo", isDirectory: true) }
    /// The engine socket and its endpoint file. Owner-only.
    public var run: URL { root.appendingPathComponent("run", isDirectory: true) }
    /// Crash and hang reports MetricKit hands to Rick. They stay on this Mac.
    /// Screen stills, compacted video chunks and `timeline.sqlite`. Holds what was on screen, so it is owner-only and stays out of backups.
    public var timeline: URL { root.appendingPathComponent("timeline", isDirectory: true) }
    /// Meeting audio, one folder per meeting. Owner-only.
    public var meetings: URL { root.appendingPathComponent("meetings", isDirectory: true) }
    /// What the nudge engine remembers: what was declined, what was shown, and a capped log of its decisions.
    public var proactive: URL { root.appendingPathComponent("proactive", isDirectory: true) }
    /// Per-VM token folders and screenshots of the task sandbox. Holds a VM's access token while it runs, so it is owner-only.
    public var sandbox: URL { root.appendingPathComponent("sandbox", isDirectory: true) }
    public var diagnostics: URL { logs.appendingPathComponent("diagnostics", isDirectory: true) }
    public var logFile: URL { logs.appendingPathComponent("rick.log") }
    public var database: URL { data.appendingPathComponent(Self.databaseName) }

    /// `url` as a path under `root`, the form that stays valid when the folder moves.
    public func relativePath(_ url: URL) -> String {
        String(url.path.dropFirst(root.path.count).drop { $0 == "/" })
    }

    public func prepare() throws {
        for folder in [root, skills, memory, models, logs, data, attachments, history] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        for folder in [timeline, meetings] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    }
}
