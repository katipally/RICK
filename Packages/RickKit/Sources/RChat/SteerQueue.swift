import Foundation
import os
import RCore

/// Messages sent while a turn runs. They wait here, off the transcript, until the loop reaches a safe boundary
/// between rounds, so a message never lands inside a running tool. Nothing here is lost by Stop: the owner drains what is left.
/// Every surface uses the same calls. All operations are O(n) in the queued messages, bounded by `maxItems`.
public final class SteerQueue: Sendable {
    public struct Item: Sendable, Equatable, Identifiable {
        public let id: Int
        public let text: String
        /// Sent by the model through the task tool, so it is not the person's words.
        public let fromModel: Bool
    }

    public static let maxItems = 20
    public static let maxCharacters = 8_000
    public static let maxTotalCharacters = 32_000

    private struct State {
        var items: [Item] = []
        var next = 0
        var characters = 0
        var nextWaiter = 0
        var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    /// Nil when the message is blank or the queue is full. A longer message is cut to `maxCharacters`.
    @discardableResult
    public func push(_ text: String, fromModel: Bool = false) -> Item? {
        let words = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxCharacters))
        guard !words.isEmpty else { return nil }
        let (item, woken) = state.withLock { state -> (Item?, [CheckedContinuation<Void, Never>]) in
            guard state.items.count < Self.maxItems, state.characters + words.count <= Self.maxTotalCharacters else { return (nil, []) }
            defer { state.next += 1; state.waiters = [:] }
            let item = Item(id: state.next, text: words, fromModel: fromModel)
            state.items.append(item); state.characters += words.count
            return (item, Array(state.waiters.values))
        }
        woken.forEach { $0.resume() }
        return item
    }

    /// Returns at once while a message waits, otherwise when the next one is pushed. Cancelling the caller releases it.
    public func arrival() async {
        let id = state.withLock { state in defer { state.nextWaiter += 1 }; return state.nextWaiter }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let ready = state.withLock { state in
                    if !state.items.isEmpty || Task.isCancelled { return true }
                    state.waiters[id] = continuation
                    return false
                }
                if ready { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.waiters.removeValue(forKey: id) }?.resume()
        }
    }

    @discardableResult
    public func withdraw(_ id: Int) -> Bool {
        state.withLock { state in
            guard let index = state.items.firstIndex(where: { $0.id == id }) else { return false }
            state.characters -= state.items.remove(at: index).text.count
            return true
        }
    }

    /// Takes everything queued, oldest first.
    public func drain() -> [Item] {
        state.withLock { state in
            defer { state.items = []; state.characters = 0 }
            return state.items
        }
    }

    public var pending: [Item] { state.withLock { $0.items } }

    /// One message for the model, in the order the person sent them. The model's own items are quoted, since the message is kept as the person's and later turns read it back.
    public static func joined(_ items: [Item]) -> String { items.map { ($0.fromModel ? QuotedText.marker : "") + $0.text }.joined(separator: "\n\n") }
}
