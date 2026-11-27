import Foundation
import os
import RChat
import RHome
import RToolsCore

/// One change Rick made to itself, for the reply and for a card that offers Undo.
public struct SelfChange: Sendable, Equatable {
    /// The tool that made it: `settings`, `models`, `connections` or `meetings`.
    public var area: String
    public var key: String
    public var old: String
    public var new: String
    /// Nil when the change cannot be undone.
    public var undoID: String?

    public init(area: String, key: String, old: String, new: String, undoID: String? = nil) {
        self.area = area; self.key = key; self.old = old; self.new = new; self.undoID = undoID
    }

    /// The one place a change becomes what the model reads. A card payload with an Undo action attaches here.
    public func reported() -> String {
        "\(key): \(old) -> \(new)" + (undoID.map { "\n[Undo with id \($0)]" } ?? "")
    }
}

extension SelfChange {
    /// `reported()`, with the change also on a card whose Undo runs the tool's own `undo`.
    func reported(on gate: ToolGate) -> String {
        let undo = undoID.map { WidgetAction(tool: area, args: ["action": "undo", "id": .text($0)]) }
        let text = "\(key): \(old) -> \(new)"
        if let card = try? WidgetTree.notice(text, undo: undo) { gate.attach(card, fallback: "\(key) is now \(Page.clip(new, 200)).") }
        return reported()
    }
}

/// What the self-control tools can put back, newest first, in memory only: an id from before Rick restarted is gone, and no id repeats across launches, so a stale one from an old chat names nothing.
/// A ring, so a push and a pop cost the same however full it is.
public final class SelfUndoLog: Sendable {
    private struct Entry: Sendable {
        let id: String
        let summary: String
        let revert: @Sendable () async throws -> Void
        /// Set while its revert runs, so a second undo of the same entry waits for the first to settle it.
        var reverting = false
    }

    private struct Ring: Sendable {
        var slots: [Entry?]
        var head = 0, count = 0, serial = 0

        init(depth: Int) { slots = Array(repeating: nil, count: max(depth, 1)) }

        mutating func push(_ entry: Entry) {
            if count == slots.count { slots[head] = entry; head = (head + 1) % slots.count }
            else { slots[(head + count) % slots.count] = entry; count += 1 }
        }

        /// Marks the entry with this id, or the newest one, as being reverted and returns it. The entry stays in its slot until `finish`. O(depth).
        mutating func claim(_ id: String?) -> Entry? {
            for offset in (0..<count).reversed() {
                let index = (head + offset) % slots.count
                guard let entry = slots[index], !entry.reverting, id == nil || entry.id == id else { continue }
                slots[index]?.reverting = true
                return entry
            }
            return nil
        }

        /// Drops the entry once its revert worked, and keeps it for another try when it did not. O(depth).
        mutating func finish(_ id: String, reverted: Bool) {
            guard let index = (0..<count).map({ (head + $0) % slots.count }).first(where: { slots[$0]?.id == id }) else { return }
            if reverted { slots[index] = nil } else { slots[index]?.reverting = false }
            while count > 0, slots[(head + count - 1) % slots.count] == nil { count -= 1 }
        }
    }

    private let ring: OSAllocatedUnfairLock<Ring>
    private let launch: String

    /// `launch` tells this log's ids from every other launch's. A test passes its own to get ids it can name.
    public init(depth: Int = RickLimits.SelfControl.undoDepth, launch: String = String(UUID().uuidString.prefix(6)).lowercased()) {
        ring = OSAllocatedUnfairLock(initialState: Ring(depth: depth)); self.launch = launch
    }

    /// Keeps `revert`, which puts the change back, and returns the id that asks for it. O(1).
    func push(_ summary: String, revert: @escaping @Sendable () async throws -> Void) -> String {
        ring.withLock { ring in
            ring.serial += 1
            let entry = Entry(id: "s\(ring.serial)-\(launch)", summary: summary, revert: revert)
            ring.push(entry)
            return entry.id
        }
    }

    /// Puts back the change with this id, or the newest one. A revert that fails leaves the change in the log to be tried again.
    func undo(_ id: String?) async throws -> String {
        guard let entry = ring.withLock({ $0.claim(id) }) else {
            throw ChatError.invalidRequest(id.map { "No change has the id \($0). Only the last \(RickLimits.SelfControl.undoDepth) since Rick started can be undone." } ?? "There is nothing to undo.")
        }
        do { try await entry.revert() } catch { ring.withLock { $0.finish(entry.id, reverted: false) }; throw error }
        ring.withLock { $0.finish(entry.id, reverted: true) }
        return "Undone: \(entry.summary)."
    }
}

/// One change to a piece of Rick's own state, worked out once. The card shows `line`, and `apply` writes exactly `new`, but only while the state is still `old`: a change that moved in between is refused,
/// not replaced by another. It keeps what `undo` needs, which puts `old` back only while the state is still `new`.
struct SelfEdit<State: Equatable & Sendable>: Sendable {
    let area: String
    let key: String
    let old: State
    let new: State
    let show: @Sendable (State) -> String
    let read: @Sendable () async throws -> State?
    let write: @Sendable (State) async throws -> Void

    var changes: Bool { old != new }
    var line: String { "\(key): \(show(old)) -> \(show(new))" }

    func apply(log: SelfUndoLog, gate: ToolGate) async throws -> String {
        guard try await read() == old else { throw ChatError.invalidRequest("\(key) changed after the change was planned, so nothing was applied. Ask again.") }
        try await write(new)
        let (key, old, new, read, write) = (key, old, new, read, write)
        let id = log.push("\(key) back to \(show(old))") {
            guard try await read() == new else { throw ChatError.invalidRequest("\(key) has changed since, so it was left as it is.") }
            try await write(old)
        }
        return SelfChange(area: area, key: key, old: show(old), new: show(new), undoID: id).reported(on: gate)
    }
}
