import Foundation
import FoundationModels
import RChat
import RHome
import RToolsCore

@Generable public enum WaitKind: String, Sendable { case file_exists, file_changed, url_contains, process_exit, screen_unlocked }

@Generable public struct WaitArguments: Sendable {
    public var kind: WaitKind
    @Guide(description: "file_exists and file_changed: the file path") public var path: String?
    @Guide(description: "url_contains: the public web address") public var url: String?
    @Guide(description: "url_contains: text the page must contain") public var text: String?
    @Guide(description: "process_exit: the process id") public var pid: Int?
    @Guide(description: "Give up after this many hours, default 24, at most 168") public var hours: Int?
}

/// Parks the running task until a condition holds. The engine ends the turn when it finishes, shows the task as waiting, checks the condition in code and resumes the task.
public struct WaitTool: Tool, RepeatTolerant {
    public static let defaultHours = 24, maxHours = 168
    public let name = "wait_until"
    public let description = "Pause this task until something happens, then continue it. Kinds: file_exists or file_changed (path), url_contains (url and text), process_exit (pid), screen_unlocked (the person unlocks the Mac). Rick checks in code, so waiting costs nothing. After calling it, tell the user what you wait for and end your reply."
    let gate: ToolGate
    let paths: FilePaths
    let now: @Sendable () -> Date
    let register: @Sendable (WaitSpec, String, Date) async throws -> String

    /// `register` stores the wait for the task this tool was built for and returns its id.
    public init(system: ToolSystem, approver: Approver, trace: ToolTrace, taskID: TaskID?, caller: String, register: @escaping @Sendable (WaitSpec, String, Date) async throws -> String) {
        gate = ToolGate(approver: approver, trace: trace, taskID: taskID, caller: caller)
        paths = FilePaths(home: system.home, protected: system.protectedFolders)
        now = system.now
        self.register = register
    }

    public func call(arguments a: WaitArguments) async throws -> String {
        try await gate.run(name, a.kind.rawValue, a.path ?? a.url ?? a.pid.map(String.init) ?? "", ask: { ApprovalScope.unvouched.map { Ask("Check \($0) until it contains \"\(a.text ?? "")\"", .externalEffect, alwaysAsk: WebGuard.unvouched) } }) {
            let hours = min(max(a.hours ?? Self.defaultHours, 1), Self.maxHours)
            var spec: WaitSpec, summary: String
            switch a.kind {
            case .file_exists, .file_changed:
                let url = try paths.resolve(a.path)
                try paths.checkReadable(url)
                spec = WaitSpec(kind: a.kind == .file_exists ? .fileExists : .fileChanged, path: url.path)
                if a.kind == .file_changed { spec.baseline = FileFingerprint.of(url.path) }
                summary = (a.kind == .file_exists ? "\(WaitProbe.shown(url.path)) to exist" : "\(WaitProbe.shown(url.path)) to change")
            case .url_contains:
                guard let text = a.text.nonEmpty, let raw = a.url.nonEmpty, let url = URL(string: raw.contains("://") ? raw : "https://" + raw), WebGuard.allows(url) else {
                    throw ChatError.invalidRequest("Provide a public http or https url and the text to wait for.")
                }
                try await gate.sentinel(url.absoluteString, via: name)
                spec = WaitSpec(kind: .urlContains, url: url.absoluteString, text: String(text.prefix(200)))
                summary = "\(url.host() ?? url.absoluteString) to contain \"\(spec.text!)\""
            case .process_exit:
                guard let pid = a.pid.flatMap({ Int32(exactly: $0) }), pid > 1, let started = WaitProbe.startTime(of: pid) else { throw ChatError.invalidRequest("No running process has that id.") }
                spec = WaitSpec(kind: .processExit, pid: pid, started: started)
                summary = "process \(pid) to exit"
            case .screen_unlocked:
                spec = WaitSpec(kind: .screenUnlocked)
                summary = "the Mac to be unlocked"
            }
            let id = try await register(spec, summary, now().addingTimeInterval(TimeInterval(hours) * 3600))
            return "Waiting (\(id)) for \(summary). This task pauses when your reply ends and continues when it happens, or in \(hours) hours if it never does. Tell the user what you are waiting for, then stop."
        }
    }
}
