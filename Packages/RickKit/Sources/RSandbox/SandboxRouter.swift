import Foundation
import RChat
import RHome

/// Chooses where a delegated task runs. Pure: the same goal and hints always give the same answer and the same reasons, so a restarted task lands where it started.
/// Cost is one pass of each pattern over the goal, O(goal length).
public enum SandboxRouter {
    public enum Target: String, Sendable, Equatable { case mac, sandbox }

    public struct Hints: Sendable, Equatable {
        /// What the person asked for; anything but `auto` wins over every rule.
        public var requested: TaskTarget
        /// Whether a VM can be used at all: the sandbox is on and lume is installed.
        public var sandboxAvailable: Bool
        /// Delegated tasks already running, which share this Mac's screen, pointer and logins.
        public var runningTasks: Int
        public init(requested: TaskTarget = .auto, sandboxAvailable: Bool = true, runningTasks: Int = 0) {
            self.requested = requested; self.sandboxAvailable = sandboxAvailable; self.runningTasks = runningTasks
        }
    }

    public struct Decision: Sendable, Equatable {
        public let target: Target
        public let reasons: [String]
        /// One line for a task's journal.
        public var summary: String { (target == .sandbox ? "Runs in a sandbox VM: " : "Runs on this Mac: ") + reasons.joined(separator: "; ") + "." }
    }

    /// Work that only the person's own Mac can do: their accounts, apps, files and screen. A VM holds none of them and never receives their credentials.
    private static let needsMac = NSRegularExpression.constant(
        #"\b(?:my|our) (?:account|accounts|inbox|e-?mail|gmail|calendar|contacts|messages|imessage|reminders|notes|photos|icloud|keychain|passwords?|bank|schedule|desktop|downloads?|documents|folder|files?|screen|clipboard|mac|browser|tabs?)\b|\b(?:log(?:ged)? ?in|sign(?:ed)? ?in|signed-in) (?:to|as|with|on)\b|\bthis mac\b|\bon my\b|\bfinder\b|\bsafari\b|\bapple (?:mail|music|notes)\b|~/|/users/\w+"#, options: .caseInsensitive)
    private static let longRunning = NSRegularExpression.constant(
        #"\b(?:overnight|for hours|hours of|every (?:minute|hour|day)|keep (?:checking|trying|running|watching)|monitor|watch for|crawl|scrape|batch|bulk|thousands|hundreds of|benchmark|compile|full build|test suite|run (?:all )?(?:the )?tests|long[- ]running|in the background|leave it running)\b"#, options: .caseInsensitive)
    private static let riskyShell = NSRegularExpression.constant(
        #"\b(?:install|uninstall|brew|pip3?|npm|npx|cargo|gem|sudo|chmod|chown|launchctl|defaults write|rm -rf|curl [^|]*\| ?(?:ba|z)?sh|run (?:this|that|the) (?:script|binary|installer|code)|execute (?:this|that|the)|set ?up (?:a|an|the) (?:server|environment|dev)|try (?:this|that|out) (?:app|tool|package))\b"#, options: .caseInsensitive)
    private static let untrusted = NSRegularExpression.constant(
        #"\b(?:download|untrusted|unknown (?:file|app|binary|site)|suspicious|sketchy|malware|phishing|from the internet|random (?:site|link|file)|cracked|keygen)\b|\.(?:dmg|pkg|zip|exe)\b"#, options: .caseInsensitive)
    private static let parallel = NSRegularExpression.constant(#"\b(?:in parallel|at the same time|simultaneously|alongside|while i (?:work|use|am))\b"#, options: .caseInsensitive)

    public static func decide(goal: String, hints: Hints = Hints()) -> Decision {
        switch hints.requested {
        case .mac: return Decision(target: .mac, reasons: ["you asked for this Mac"])
        case .sandbox: return Decision(target: .sandbox, reasons: ["you asked for a sandbox"])
        case .auto: break
        }
        guard hints.sandboxAvailable else { return Decision(target: .mac, reasons: ["the sandbox is not available"]) }
        let text = String(goal.prefix(4000))
        // A VM cannot do what needs the person's own logins and files, so that need decides before any risk does. Approvals still guard the risky part.
        if needsMac.hasMatch(in: text) { return Decision(target: .mac, reasons: ["it needs your own accounts, files or apps"]) }
        let reasons = [
            (longRunning, "it is long-running"),
            (riskyShell, "it installs or runs unknown code"),
            (untrusted, "it handles untrusted downloads"),
            (parallel, "it runs beside other work")
        ].filter { $0.0.hasMatch(in: text) }.map(\.1) + (hints.runningTasks > 0 && needsScreen.hasMatch(in: text) ? ["another task already uses this Mac's screen"] : [])
        return reasons.isEmpty ? Decision(target: .mac, reasons: ["it is quick and low risk"]) : Decision(target: .sandbox, reasons: reasons)
    }

    /// Work that drives an app's window, so two of them on one Mac fight over the pointer and focus.
    private static let needsScreen = NSRegularExpression.constant(#"\b(?:click|type|open|app|window|menu|button|website|browse|page)\b"#, options: .caseInsensitive)

    /// What a sandboxed task must not reach on this Mac. The app removes these from the task's tools: the VM's own MCP server and `sandbox` replace them.
    public static let hostTools: Set<String> = [
        "apps", "board", "brief", "browse", "calendar", "card", "chat_search", "clipboard", "computer", "contacts", "desktop_worker", "files", "generate_image", "mail", "meeting_search", "memory", "messages", "notify",
        "reminders", "schedule", "screen_context", "shell", "shortcuts", "task", "timeline", "verify_task", "verify_window_dom", "wait_until", "window_dom"
    ]
}
