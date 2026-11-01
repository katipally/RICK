import Foundation
import FoundationModels
import RChat

/// Runs AppleScript out of process so it has a timeout, can be cancelled and takes arguments as data, never as script text.
struct AppleScript {
    let process: any ProcessRunning

    func run(_ script: String, _ arguments: [String], app: String, timeout: Duration = .seconds(30)) async throws -> String {
        let result = try await process.run(ProcessSpec("/usr/bin/osascript", ["-e", script, "--"] + arguments, timeout: timeout))
        if result.timedOut { throw ChatError.unavailable("\(app) did not answer in time.") }
        guard result.status == 0 else {
            if result.output.contains("-1743") || result.output.contains("-1744") {
                throw ChatError.unavailable("Rick is not allowed to control \(app). Enable it in System Settings > Privacy & Security > Automation, then try again.")
            }
            throw ChatError.invalidRequest("\(app) failed: " + Page.clip(result.output.nonEmpty ?? "exit \(result.status)", 300))
        }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

@Generable public enum MailAction: String, Sendable { case send, inbox }

@Generable public struct MailArguments: Sendable {
    public var action: MailAction
    @Guide(description: "send: email addresses separated by commas") public var to: String?
    public var subject: String?
    public var body: String?
    @Guide(description: "inbox: only messages whose sender or subject contains this") public var query: String?
    @Guide(description: "Page offset from a more-available hint") public var offset: Int?
}

public struct MailTool: Tool {
    public let name = "mail"
    public let description = "Send email with Mail or list recent inbox headers. send always asks the user."
    static let inboxCount = 40
    let gate: ToolGate
    let script: AppleScript

    public func call(arguments a: MailArguments) async throws -> String {
        try await gate.run(name, a.action.rawValue, a.to ?? a.query ?? "", ask: {
            guard a.action == .send else { return nil }
            let (recipients, subject, body) = try draft(a)
            return Ask("Send email\nTo: \(recipients.joined(separator: ", "))\nSubject: \(subject)\n\n" + Page.clip(body, 400), .externalEffect)
        }) {
            switch a.action {
            case .send:
                let (recipients, subject, body) = try draft(a)
                _ = try await script.run(Self.sendScript, [subject, body] + recipients, app: "Mail")
                return "Sent to \(recipients.joined(separator: ", "))."
            case .inbox:
                let raw = try await script.run(Self.inboxScript, [String(Self.inboxCount)], app: "Mail", timeout: .seconds(45))
                let query = a.query.nonEmpty
                let rows = raw.split(separator: "\n").compactMap { row -> String? in
                    let f = row.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                    guard f.count >= 4, query.map({ f[0].localizedCaseInsensitiveContains($0) || f[1].localizedCaseInsensitiveContains($0) }) ?? true else { return nil }
                    return (f[3] == "true" ? "" : "[unread] ") + "\(f[2]) | \(f[0]) | \(f[1])"
                }
                return Page.lines(rows, offset: a.offset, size: 15, empty: "No matching messages among the latest \(Self.inboxCount).", limit: gate.window)
            }
        }
    }

    private func draft(_ a: MailArguments) throws -> ([String], String, String) {
        let recipients = (a.to ?? "").split(whereSeparator: { ",; \n".contains($0) }).map(String.init)
        guard !recipients.isEmpty, recipients.count <= 10, recipients.allSatisfy({ $0.wholeMatch(of: /[^@\s]+@[^@\s]+\.[^@\s]+/) != nil }) else {
            throw ChatError.invalidRequest("Provide up to 10 email addresses in to. Look up names with contacts first.")
        }
        guard let subject = a.subject.nonEmpty, let body = a.body.nonEmpty else { throw ChatError.invalidRequest("Provide subject and body.") }
        return (recipients, subject, body)
    }

    static let sendScript = """
    on run argv
        set n to count of argv
        tell application "Mail"
            set msg to make new outgoing message with properties {subject:item 1 of argv, content:item 2 of argv, visible:false}
            repeat with i from 3 to n
                tell msg to make new to recipient at end of to recipients with properties {address:item i of argv}
            end repeat
            send msg
        end tell
    end run
    """

    static let inboxScript = """
    on run argv
        set n to (item 1 of argv) as integer
        tell application "Mail"
            set total to count of messages of inbox
            if total < n then set n to total
            if n = 0 then return ""
            set recent to messages 1 thru n of inbox
            set senders to sender of recent
            set subjects to subject of recent
            set dates to date received of recent
            set reads to read status of recent
        end tell
        set out to ""
        repeat with i from 1 to n
            set out to out & (item i of senders) & tab & (item i of subjects) & tab & ((item i of dates) as string) & tab & ((item i of reads) as string) & linefeed
        end repeat
        return out
    end run
    """
}

@Generable public struct MessagesArguments: Sendable {
    @Guide(description: "Phone number with country code, or Apple ID email") public var to: String
    public var text: String
}

public struct MessagesTool: Tool {
    public let name = "messages"
    public let description = "Send an iMessage or SMS with Messages. Always asks the user."
    let gate: ToolGate
    let script: AppleScript

    public func call(arguments a: MessagesArguments) async throws -> String {
        try await gate.run(name, "send", a.to, ask: {
            let (handle, text) = try draft(a)
            return Ask("Send message to \(handle):\n" + Page.clip(text, 400), .externalEffect)
        }) {
            let (handle, text) = try draft(a)
            _ = try await script.run(Self.script, [handle, text], app: "Messages")
            return "Sent to \(handle)."
        }
    }

    private func draft(_ a: MessagesArguments) throws -> (String, String) {
        let to = a.to.trimmingCharacters(in: .whitespacesAndNewlines)
        let phone = to.filter { $0.isNumber || $0 == "+" }
        let isEmail = to.wholeMatch(of: /[^@\s]+@[^@\s]+\.[^@\s]+/) != nil
        let isPhone = to.allSatisfy { $0.isNumber || " +-().".contains($0) } && phone.filter(\.isNumber).count >= 7
        guard isEmail || isPhone else { throw ChatError.invalidRequest("Provide a phone number with country code or an email in to. Look up names with contacts first.") }
        guard let text = a.text.nonEmpty else { throw ChatError.invalidRequest("Provide text.") }
        return (isEmail ? to : phone, text)
    }

    static let script = """
    on run argv
        set handle to item 1 of argv
        set msg to item 2 of argv
        tell application "Messages"
            try
                set svc to 1st account whose service type = iMessage
                send msg to participant handle of svc
            on error
                set svc to 1st account whose service type = SMS
                send msg to participant handle of svc
            end try
        end tell
    end run
    """
}
