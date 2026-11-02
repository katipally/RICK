import Foundation

/// Messages written while the Mac could not be reached, kept in order until they are sent. Each carries the key the Mac uses to start its task once however often it is sent.
struct Outbox: Codable, Equatable {
    struct Message: Codable, Equatable, Identifiable {
        let id: UUID
        let goal: String
        let queuedAt: Date
        init(goal: String, id: UUID = UUID(), queuedAt: Date = .now) { self.id = id; self.goal = goal; self.queuedAt = queuedAt }
    }

    /// Enough for a long stretch offline, small enough that the Mac is not handed a flood of tasks at once on reconnect.
    static let limit = 20

    private(set) var messages: [Message] = []

    /// False when full: the message is not kept, and the caller says so.
    mutating func add(_ message: Message) -> Bool {
        guard messages.count < Self.limit else { return false }
        messages.append(message)
        return true
    }

    mutating func remove(_ id: UUID) { messages.removeAll { $0.id == id } }
}
