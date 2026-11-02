import Foundation

/// Tokenization is CPU work repeated by context fitting and later conversation turns.
/// Keep a bounded cache owned by the loaded model, and serialize its tokenizer access.
final class TokenCountCache: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Int] = [:]
    private var bytes = 0
    /// Keys in insertion order, so eviction drops the oldest without scanning the dictionary.
    private var order: [String] = []
    private let maxEntries: Int
    private let maxBytes: Int
    private let encode: @Sendable (String) -> Int

    init(maxEntries: Int = 512, maxBytes: Int = 1_048_576, encode: @escaping @Sendable (String) -> Int) {
        self.maxEntries = maxEntries; self.maxBytes = maxBytes; self.encode = encode
    }

    func count(_ text: String) -> Int {
        lock.withLock {
            if let cached = values[text] { return cached }
            let result = encode(text)
            let size = text.utf8.count
            guard maxEntries > 0, size <= maxBytes else { return result }
            if values.count >= maxEntries || size > maxBytes - bytes { evictOldestHalf(making: size) }
            values[text] = result
            order.append(text)
            bytes += size
            return result
        }
    }

    /// Drops the oldest entries until the cache is half full and `size` more bytes fit. O(n) for n entries, and only when full.
    private func evictOldestHalf(making size: Int) {
        var drop = 0
        while drop < order.count, order.count - drop > maxEntries / 2 || bytes > maxBytes / 2 || size > maxBytes - bytes {
            bytes -= order[drop].utf8.count
            values.removeValue(forKey: order[drop])
            drop += 1
        }
        order.removeFirst(drop)
    }
}
