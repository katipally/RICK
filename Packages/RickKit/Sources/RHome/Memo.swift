import Foundation
import os

/// A small thread-safe memo for a pure computation that repeats with the same input. Past `limit` entries it forgets everything, so memory stays bounded with no per-entry bookkeeping.
/// Lookup and store are O(1) on average. `make` runs outside the lock, so two racing callers may both compute a key; the last result stays.
public final class Memo<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private struct State { var values: [Key: Value] = [:]; var hits = 0, misses = 0 }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let limit: Int

    public init(limit: Int) { self.limit = max(limit, 1) }

    public func value(for key: Key, _ make: () throws -> Value) rethrows -> Value {
        if let known = state.withLock({ state -> Value? in
            let found = state.values[key]
            if found != nil { state.hits += 1 } else { state.misses += 1 }
            return found
        }) { return known }
        let made = try make()
        state.withLock { state in
            if state.values.count >= limit { state.values.removeAll() }
            state.values[key] = made
        }
        return made
    }

    public func removeAll() { state.withLock { $0.values.removeAll() } }
    public var count: Int { state.withLock { $0.values.count } }
    public var hits: Int { state.withLock { $0.hits } }
    /// Lookups that ran `make`. Tests assert it to prove a repeated call did no repeated work.
    public var misses: Int { state.withLock { $0.misses } }
}
