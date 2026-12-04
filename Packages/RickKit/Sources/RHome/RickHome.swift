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
        #if os(iOS)
        return RickHome(root: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Rick", isDirectory: true))
        #else
        return RickHome(root: URL.homeDirectory.appendingPathComponent(".rick", isDirectory: true))
        #endif
    }

    /// Pre-`~/.rick` location, whose old database the format upgrade and the data eraser delete.
    public static var legacyDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Rick", isDirectory: true)
    }

    public var settings: URL { root.appendingPathComponent("settings.json") }
    public var mcp: URL { root.appendingPathComponent("mcp.json") }
    public var skills: URL { root.appendingPathComponent("skills", isDirectory: true) }
    /// One `<name>.md` per routine Rick runs on a schedule: settings between `---` lines, then the prompt. Mac only; the folder never exists on iOS.
    public var routines: URL { root.appendingPathComponent("routines", isDirectory: true) }
    /// The standing checklist Rick works through on a heartbeat.
    public var heartbeat: URL { root.appendingPathComponent("HEARTBEAT.md") }
    /// One `<bundle id>.json` command map per app that has a generated CLI.
    public var apps: URL { root.appendingPathComponent("apps", isDirectory: true) }
    /// The routes Rick learned from its own verified runs, one JSON file.
    public var routes: URL { root.appendingPathComponent("routes.json") }
    public var memory: URL { root.appendingPathComponent("memory", isDirectory: true) }
    /// One folder per named agent, `agents/<id>`, which is also where its files live. `agents.json` lists them.
    public var agents: URL { root.appendingPathComponent("agents", isDirectory: true) }
    public var agentProfiles: URL { root.appendingPathComponent("agents.json") }
    /// One folder per long job, `jobs/<task id>`: its goal note, progress notes and chain state.
    public var jobs: URL { root.appendingPathComponent("jobs", isDirectory: true) }
    public var models: URL { root.appendingPathComponent("models", isDirectory: true) }
    public var logs: URL { root.appendingPathComponent("logs", isDirectory: true) }
    public var data: URL { root.appendingPathComponent("data", isDirectory: true) }
    public var history: URL { root.appendingPathComponent("history", isDirectory: true) }
    public var attachments: URL { data.appendingPathComponent("attachments", isDirectory: true) }
    /// Rick's own browser profiles. Holds login copies when the user allows them, so it stays out of backups.
    public var browser: URL { root.appendingPathComponent("browser", isDirectory: true) }
    /// Prior state of Rick's changes, kept so `rick undo` can reverse them.
    public var undo: URL { root.appendingPathComponent("undo", isDirectory: true) }
    /// Tool results too large for the model's window, saved whole, one `<digest>.txt` each, so they can be read in pages. Cleared after a day.
    public var results: URL { root.appendingPathComponent("scratch", isDirectory: true).appendingPathComponent("results", isDirectory: true) }
    /// The engine socket and its endpoint file. Owner-only.
    public var run: URL { root.appendingPathComponent("run", isDirectory: true) }
    /// The socket and token the browser extension's host connects to. Owner-only.
    public var extensionBridge: URL { run.appendingPathComponent("browser", isDirectory: true) }
    /// Crash and hang reports MetricKit hands to Rick. They stay on this Mac.
    /// Meeting audio, one folder per meeting. Owner-only.
    public var meetings: URL { root.appendingPathComponent("meetings", isDirectory: true) }
    /// What the nudge engine remembers: what was declined, what was shown, and a capped log of its decisions.
    public var proactive: URL { root.appendingPathComponent("proactive", isDirectory: true) }
    /// The local indexes of personal sources and the graph built from them. Holds messages, mail and browsing, so it is owner-only and stays out of backups.
    public var sources: URL { root.appendingPathComponent("sources", isDirectory: true) }
    public var diagnostics: URL { logs.appendingPathComponent("diagnostics", isDirectory: true) }
    public var logFile: URL { logs.appendingPathComponent("rick.log") }
    public var database: URL { data.appendingPathComponent(Self.databaseName) }
    /// The tokens the selected model used today, which Settings > Usage shows and the day's limit reads.
    public var usage: URL { data.appendingPathComponent("usage.json") }
    /// The tokens background learning used today, held to the unattended limit apart from the day's count.
    public var backgroundUsage: URL { data.appendingPathComponent("usage-background.json") }

    /// `url` as a path under `root`, the form that stays valid when the folder moves.
    public func relativePath(_ url: URL) -> String {
        String(url.path.dropFirst(root.path.count).drop { $0 == "/" })
    }

    /// Every folder is owner-only. One that another process, or an older Rick, made first keeps the mode it was made with, so each is tightened at every launch.
    /// On iOS only the folders the phone uses exist. They stay readable after the first unlock so a background fetch can open the database, and out of device backups because the data is in iCloud.
    public func prepare() throws {
        #if os(iOS)
        let folders = [root, memory, logs, data, attachments]
        let attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700, .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        #else
        let folders = [root, skills, memory, models, logs, data, attachments, history, meetings]
        let attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        #endif
        for folder in folders {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: attributes)
            try FileManager.default.setAttributes(attributes, ofItemAtPath: folder.path)
        }
        #if os(iOS)
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var backedUp = root
        try backedUp.setResourceValues(excluded)
        #endif
    }

    /// Renames a database that cannot be read, with its journal files, so the caller can open a fresh one and the old file stays recoverable.
    public static func setAsideCorruptDatabase(atPath path: String) {
        let aside = "\(path).corrupt-\(Int(Date.now.timeIntervalSince1970))"
        RickLog.error("\((path as NSString).lastPathComponent) is unreadable; moved it aside as \((aside as NSString).lastPathComponent) and started a new one.")
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.moveItem(atPath: path + suffix, toPath: aside + suffix) }
    }
}
