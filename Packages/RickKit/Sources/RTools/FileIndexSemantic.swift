import Accelerate
import Foundation
import GRDB

/// Names embedded in the background and searched by meaning, beside the text index.
/// Vectors are keyed by entry id and made from the name alone, so a move keeps its vector and a rename, or an id that now belongs to another name, is embedded again.
/// The embedding pass is a merge join of two id-ordered streams (entries and vectors), O(N) per pass and O(batch) memory.
actor SemanticIndex {
    /// A match needs both: a cosine of at least `cosineFloor`, and a z score (distance above the mean of every vector's score, in standard deviations) past `zGate(rows)`.
    /// The best of n unrelated names sits near sqrt(2 ln n) deviations out, so the bar follows the corpus: 5.1 at 400 rows, 6.5 at 200,000.
    /// Measured on real names: gibberish queries top out near that noise level (median z 5.0 at 200,000 rows), real queries and concepts mostly above 6.5.
    static let cosineFloor: Float = 0.7
    static let zMargin: Float = 1.6
    static func zGate(rows: Int) -> Float { (2 * log(Float(max(rows, 2)))).squareRoot() + zMargin }
    static let passBatch = 2048
    static let embedBatch = 128
    /// Rows scanned once the index is scoped to a folder: the best this many corpus wide, then filtered.
    static let scopedCandidates = 2000
    static let retryUnavailable = Duration.seconds(300)
    static let retryOffline = Duration.seconds(3600)

    private let embedder: any EntryEmbedder
    private let store: VectorStore
    private let pool: @Sendable () -> DatabasePool?
    private let gate: IndexGate
    private let maxVectors: Int
    /// A burst of file events is one pass: the pass waits this long after the first, and one more request made meanwhile queues one more pass.
    private let settle: Duration
    private let report: @Sendable (Int, Bool) -> Void
    private let wake = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var worker: Task<Void, Never>?
    private var matrix: VectorMatrix?
    private var matrixIdle: Task<Void, Never>?
    private var installFailed = false

    init(embedder: any EntryEmbedder, store: VectorStore, maxVectors: Int, settle: Duration = .seconds(20), gate: IndexGate, pool: @escaping @Sendable () -> DatabasePool?, report: @escaping @Sendable (Int, Bool) -> Void) {
        self.embedder = embedder; self.store = store; self.maxVectors = maxVectors; self.settle = settle; self.gate = gate; self.pool = pool; self.report = report
    }

    nonisolated func nudge() { wake.continuation.yield() }

    func start() {
        guard worker == nil else { return }
        report(store.count, false)
        let signals = wake.stream
        worker = Task(priority: .background) { [weak self] in
            for await _ in signals {
                guard let self else { return }
                try? await Task.sleep(for: self.settle)
                await self.backfill()
            }
        }
    }

    func stop() {
        worker?.cancel()
        worker = nil
        matrix = nil
        matrixIdle?.cancel()
    }

    // MARK: - Embedding pass

    private func backfill() async {
        while !Task.isCancelled {
            do {
                try await pass()
                report(store.count, false)
                return
            } catch EmbedderError.notInstalled {
                report(store.count, false)
                guard !installFailed else { await retryLater(Self.retryOffline); continue }
                do { try await embedder.install() } catch { installFailed = true }
            } catch EmbedderError.unavailable {
                report(store.count, false)
                await retryLater(Self.retryUnavailable)
            } catch is CancellationError {
                return
            } catch {
                report(store.count, false)
                await retryLater(Self.retryUnavailable)
            }
        }
    }

    private func retryLater(_ delay: Duration) async {
        installFailed = false
        try? await Task.sleep(for: delay)
    }

    /// Embeds every entry whose vector is missing or made from another name, lowest id first, in committed batches, so a stop loses at most one batch.
    private func pass() async throws {
        var cursor: Int64 = 0
        while !Task.isCancelled {
            await gate.clear()
            guard let main = pool() else { return }
            let after = cursor
            let entries = try await main.read { db in
                try Row.fetchAll(db, sql: "SELECT id, name FROM entry WHERE id > ? ORDER BY id LIMIT \(Self.passBatch)", arguments: [after]).map { ($0["id"] as Int64, $0["name"] as String) }
            }
            guard let last = entries.last?.0 else { break }
            let have = try store.names(in: (cursor + 1)...last)
            let live = Set(entries.map(\.0))
            let orphans = have.keys.filter { !live.contains($0) }
            if !orphans.isEmpty { try store.delete(Array(orphans)) }
            let room = max(maxVectors - store.count, 0)
            let pending = entries.filter { have[$0.0] != $0.1 }
            try await embed(Array(pending.prefix(room)), replacing: pending.contains { have[$0.0] != nil })
            cursor = last
        }
    }

    /// `replacing`: some ids already have a vector from an older name, so the in-memory rows would be stale; they load again on the next query.
    private func embed(_ pending: [(Int64, String)], replacing: Bool) async throws {
        guard !pending.isEmpty else { return }
        var made: [String: (scale: Float, codes: [Int8])] = [:]
        for name in Set(pending.map(\.1)) { if let known = try store.stored(named: name) { made[name] = known } }
        let fresh = Array(Set(pending.map(\.1)).subtracting(made.keys))
        report(store.count, true)
        for start in stride(from: 0, to: fresh.count, by: Self.embedBatch) {
            await gate.clear()
            try Task.checkCancellation()
            let names = Array(fresh[start..<min(start + Self.embedBatch, fresh.count)])
            for (name, vector) in zip(names, try await embedder.embed(names, as: .document)) { made[name] = VectorStore.quantize(vector) }
            try? await Task.sleep(for: .milliseconds(25))
        }
        let rows = pending.compactMap { id, name in made[name].map { (id: id, name: name, scale: $0.scale, codes: $0.codes) } }
        try store.put(rows)
        if replacing { matrix = nil } else { for row in rows { matrix?.append(id: row.id, scale: row.scale, codes: row.codes) } }
        report(store.count, true)
    }

    // MARK: - Query

    /// The entries whose names are closest in meaning to `text`, best first, or nil while the model or the vectors are not there.
    /// Costs one query embedding plus O(N * d) for the scan and O(m log m) for the m rows past the bars.
    func nearest(_ text: String, under range: [String]?, limit: Int) async -> [FileHit]? {
        guard let main = pool(), store.count > 0 else { return nil }
        guard let query = try? await embedder.embed([text], as: .query).first else { return nil }
        guard let matrix = try? loadedMatrix() else { return nil }
        scheduleRelease()
        let scores = matrix.scores(for: query)
        guard !scores.isEmpty else { return nil }
        let mean = vDSP.mean(scores), spread = max((vDSP.meanSquare(scores) - mean * mean).squareRoot(), 0.02)
        let bar = max(mean + Self.zGate(rows: scores.count) * spread, Self.cosineFloor)
        var best = scores.indices.filter { scores[$0] >= bar }.map { ($0, scores[$0]) }.sorted { $0.1 > $1.1 }
        best = Array(best.prefix(range == nil ? max(limit, 50) : Self.scopedCandidates))
        guard !best.isEmpty else { return [] }
        let ids = best.map { matrix.ids[$0.0] }
        guard let names = try? store.names(of: ids) else { return nil }
        let scope = range == nil ? "" : " AND e.path > ? AND e.path < ?"
        let found: [Int64: FileHit] = (try? await main.read { db in
            var found: [Int64: FileHit] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT e.id, e.path, e.name, e.is_dir, e.size, e.mtime FROM entry e WHERE e.id IN (SELECT value FROM json_each(?))\(scope)", arguments: StatementArguments([VectorStore.json(ids)] + (range ?? []))) {
                found[row["id"]] = FileHit(path: row["path"], name: row["name"], isDirectory: row["is_dir"], size: row["size"], modified: Date(timeIntervalSince1970: row["mtime"]), score: 0)
            }
            return found
        }) ?? [:]
        var seen = Set<Int64>()
        let hits = best.compactMap { index, score -> FileHit? in
            let id = matrix.ids[index]
            guard let hit = found[id], names[id] == hit.name, seen.insert(id).inserted else { return nil }
            return FileHit(path: hit.path, name: hit.name, isDirectory: hit.isDirectory, size: hit.size, modified: hit.modified, score: Double(score))
        }
        return Array(hits.prefix(max(limit, 50)))
    }

    /// Raw cosines of `text` against every stored vector, for calibrating the bars.
    func distribution(_ text: String) async -> (mean: Float, spread: Float, top: [Float])? {
        guard let query = try? await embedder.embed([text], as: .query).first, let matrix = try? loadedMatrix() else { return nil }
        let scores = matrix.scores(for: query)
        guard !scores.isEmpty else { return nil }
        let mean = vDSP.mean(scores)
        return (mean, max((vDSP.meanSquare(scores) - mean * mean).squareRoot(), 0.02), Array(scores.sorted(by: >).prefix(5)))
    }

    private func loadedMatrix() throws -> VectorMatrix {
        if let matrix { return matrix }
        let loaded = try store.loadMatrix()
        matrix = loaded
        return loaded
    }

    /// The matrix is 105 MB at 400,000 names: it goes after a minute without a query, and the model after its own idle time.
    private func scheduleRelease() {
        matrixIdle?.cancel()
        matrixIdle = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            guard !Task.isCancelled else { return }
            await self?.release()
        }
    }

    private func release() { matrix = nil }
}
