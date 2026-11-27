import Foundation
import RToolsCore

/// One line of what the probes found, for Settings and `rick doctor`. A probe that did not run or finish is `unknown`, never `ok`.
public struct ProbeFinding: Sendable, Equatable, Identifiable {
    public enum Group: String, Sendable, CaseIterable { case access, apps, commands }
    public enum State: Sendable, Equatable {
        case ok, needsSetup, absent, unknown
        public var word: String {
            switch self { case .ok: "ok"; case .needsSetup: "needs setup"; case .absent: "not installed"; case .unknown: "unknown" }
        }
    }
    public var group: Group
    public var name: String
    public var state: State
    public var detail: String
    public var id: String { "\(group.rawValue):\(name)" }
}

extension ProbeSnapshot {
    /// Every access, the installed-apps scan and each known command, in a fixed order. With no snapshot all of it is unknown.
    /// O(accesses + commands).
    public static func findings(_ snapshot: ProbeSnapshot?, commands: [KnownCommand] = KnownCommand.standard) -> [ProbeFinding] {
        let unfinished = snapshot?.unfinished ?? []
        func unknown(_ group: ProbeFinding.Group, _ name: String) -> ProbeFinding {
            ProbeFinding(group: group, name: name, state: .unknown, detail: snapshot == nil ? "Not checked yet." : "The check did not finish.")
        }
        var out = Access.allCases.map { access -> ProbeFinding in
            guard let snapshot, !unfinished.contains("access"), let grant = snapshot.grants[access] else { return unknown(.access, access.label) }
            switch grant {
            case .granted: return ProbeFinding(group: .access, name: access.label, state: .ok, detail: "Allowed.")
            case .notAsked: return ProbeFinding(group: .access, name: access.label, state: .needsSetup, detail: "Not asked yet. Rick asks the first time it needs it.")
            case .denied: return ProbeFinding(group: .access, name: access.label, state: .needsSetup, detail: "Off. Turn it on in System Settings, Privacy and Security.")
            }
        }
        if let snapshot, !unfinished.contains("apps") {
            out.append(ProbeFinding(group: .apps, name: "Installed apps", state: .ok,
                                    detail: "\(snapshot.apps.count) found" + (snapshot.appsTruncated ? ", and the scan stopped early so there may be more." : ".")))
        } else { out.append(unknown(.apps, "Installed apps")) }
        out += commands.map { command in
            guard let snapshot, !unfinished.contains("commands") else { return unknown(.commands, command.name) }
            guard let found = snapshot.commands[command.name] else { return ProbeFinding(group: .commands, name: command.name, state: .absent, detail: "Not installed.") }
            return ProbeFinding(group: .commands, name: command.name, state: .ok, detail: found.version ?? found.path)
        }
        return out
    }
}

extension Access {
    public var label: String {
        switch self {
        case .calendar: "Calendar"
        case .reminders: "Reminders"
        case .contacts: "Contacts"
        case .accessibility: "Accessibility"
        case .screenRecording: "Screen recording"
        }
    }
}
