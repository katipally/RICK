import Foundation

/// Tokenization is CPU work repeated by context fitting and later conversation turns.
/// Keep a bounded cache owned by the loaded model, and serialize its tokenizer access.
final class TokenCountCache: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Int] = [:]
    private var bytes = 0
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
            if values.count >= maxEntries || size > maxBytes - bytes {
                values.removeAll(keepingCapacity: true)
                bytes = 0
            }
            values[text] = result
            bytes += size
            return result
        }
    }
}
