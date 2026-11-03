import Foundation

/// Something a background task wants the person to know, surfaced away from its chat.
public struct BackgroundNotice: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        case finished(ok: Bool, summary: String)
        case question(String, options: [String])
        case progress(String)
    }

    public let id: String
    public let taskID: TaskID
    public let title: String
    public let kind: Kind
    public let at: Date

    public init(id: String, taskID: TaskID, title: String, kind: Kind, at: Date = .now) {
        self.id = id; self.taskID = taskID; self.title = title; self.kind = kind; self.at = at
    }
}
