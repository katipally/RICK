import Foundation
import FoundationModels
import RChat
import RHome

/// Everything the tools reach outside the process through. Tests replace the pieces they need.
public struct ToolSystem: Sendable {
    public var process: any ProcessRunning = LiveProcessRunner()
    public var fetcher: any Fetching = LiveFetcher()
    public var search = WebSearch()
    public var pasteboard: any Pasteboarding = LivePasteboard()
    public var workspace: any Workspacing = LiveWorkspace()
    public var notifier: any Notifying = LiveNotifier()
    public var events: any EventStoring = LiveEventStore()
    public var contacts: any ContactSearching = LiveContacts()
    public var calendar: Calendar = .autoupdatingCurrent
    public var now: @Sendable () -> Date = { Date() }
    public var home: URL = FileManager.default.homeDirectoryForCurrentUser
    /// Folders the tools may read but never change.
    public var protectedFolders: [URL] = []
    public var scratch: URL = FileManager.default.temporaryDirectory
    public var ownPID: Int32 = ProcessInfo.processInfo.processIdentifier

    public init() {}

    public static func live(rickHome: RickHome) -> ToolSystem {
        var system = ToolSystem()
        system.protectedFolders = [rickHome.root]
        return system
    }
}

public enum RickTools {
    /// Rarely needed tools dropped when the context window is tight; each schema costs prompt tokens.
    public static let tightContextOmitted: Set<String> = ["shortcuts", "mail", "messages", "notify"]

    /// One tool per domain, built for a single chat turn. `omitting` removes tools by name.
    public static func make(_ system: ToolSystem, approver: Approver, trace: ToolTrace, omitting: Set<String> = [], results: ResultBudget = .fallback) -> [any Tool] {
        let gate = ToolGate(approver: approver, trace: trace, results: results)
        let paths = FilePaths(home: system.home, protected: system.protectedFolders)
        let script = AppleScript(process: system.process)
        return [
            CalendarTool(gate: gate, store: system.events, calendar: system.calendar, now: system.now),
            RemindersTool(gate: gate, store: system.events, calendar: system.calendar, now: system.now),
            ContactsTool(gate: gate, store: system.contacts),
            FilesTool(gate: gate, paths: paths, process: system.process, workspace: system.workspace),
            ShellTool(gate: gate, paths: paths, process: system.process),
            WebTool(gate: gate, fetcher: system.fetcher, searcher: system.search),
            ClipboardTool(gate: gate, pasteboard: system.pasteboard),
            NotifyTool(gate: gate, notifier: system.notifier),
            AppsTool(gate: gate, workspace: system.workspace, paths: paths, ownPID: system.ownPID),
            ShortcutsTool(gate: gate, process: system.process, scratch: system.scratch),
            MailTool(gate: gate, script: script),
            MessagesTool(gate: gate, script: script)
        ].filter { !omitting.contains($0.name) }
    }

    public static let capabilityLine = "Tools reach Calendar, Reminders, Contacts, files, shell, web, clipboard, apps, Shortcuts, Mail and Messages. Reads run directly; changes ask the user, and a denied action is never retried."

    public static func nowLine(now: Date, calendar: Calendar) -> String {
        "Now: \(calendar.compact(now)) \(calendar.timeZone.identifier)."
    }
}
