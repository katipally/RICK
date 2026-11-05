import CryptoKit
import Foundation
import os

/// The embedding of each fact, cached in `directory` as `<id>.vec`: a first line `<model revision> TAB <hash of the text>`, then the unit vector as raw Float32.
/// A file whose first line is not the current model and text is stale, so a model change or an edit re-embeds that fact the next time it is read. Writes are atomic.
struct MemoryVectors: Sendable {
    let directory: URL
    let embedder: MemoryEmbedder
    /// Whether the fact with this id still exists, so a write that lands after a `forget` leaves no orphan.
    let isAlive: @Sendable (String) -> Bool

    /// The unit vector of `text`, not cached.
    func embed(_ text: String) -> [Float]? { embedder.embed(text).flatMap(Self.unit) }

    /// The cached vector for this fact's current text, embedding and caching it when there is none, or when the cached one has a different `dimension`. Safe to call from any thread.
    func vector(id: String, text: String, dimension: Int? = nil) -> [Float]? {
        let key = "\(embedder.revision)\t\(Self.hash(text))"
        if let cached = load(id, key: key), dimension.map({ $0 == cached.count }) ?? true { return cached }
        guard let fresh = embed(text) else { return nil }
        guard isAlive(id) else { return fresh }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? (Data((key + "\n").utf8) + fresh.withUnsafeBufferPointer { Data(buffer: $0) }).write(to: file(id), options: .atomic)
        return fresh
    }

    func remove(_ id: String) { try? FileManager.default.removeItem(at: file(id)) }

    /// Deletes the vectors of facts that are gone, such as a file the person deleted by hand. O(V) for V vector files.
    func prune(keeping isAlive: (String) -> Bool) {
        for url in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        where url.pathExtension == "vec" && !isAlive(url.deletingPathExtension().lastPathComponent) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Cosine similarity of two unit vectors, nil when they come from models of different sizes.
    static func similarity(_ a: [Float], _ b: [Float]) -> Float? {
        a.count == b.count ? zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } : nil
    }

    /// The result of `work`, or nil when it returns nil or takes longer than `limit`. A late `work` still finishes, off the caller's task, and so can still fill the cache.
    static func within<T: Sendable>(_ limit: Duration, _ work: @escaping @Sendable () -> T?) async -> T? {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let settled = OSAllocatedUnfairLock(initialState: false)
            let settle: @Sendable (T?) -> Void = { value in
                if settled.withLock({ let first = !$0; $0 = true; return first }) { continuation.resume(returning: value) }
            }
            let sleeper = Task.detached { if (try? await Task.sleep(for: limit)) != nil { settle(nil) } }
            Task.detached { settle(work()); sleeper.cancel() }
        }
    }

    private func file(_ id: String) -> URL { directory.appendingPathComponent(id + ".vec") }

    private func load(_ id: String, key: String) -> [Float]? {
        guard let data = try? Data(contentsOf: file(id)), let end = data.firstIndex(of: 10),
              String(decoding: data[..<end], as: UTF8.self) == key else { return nil }
        let body = data[data.index(after: end)...]
        let width = MemoryLayout<Float>.size
        guard !body.isEmpty, body.count % width == 0 else { return nil }
        let vector = body.withUnsafeBytes { raw in (0..<body.count / width).map { raw.loadUnaligned(fromByteOffset: $0 * width, as: Float.self) } }
        return vector.allSatisfy(\.isFinite) ? vector : nil
    }

    private static func unit(_ vector: [Float]) -> [Float]? {
        let length = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return length > 0 && length.isFinite ? vector.map { $0 / length } : nil
    }

    private static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}
