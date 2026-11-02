import Accelerate
import Foundation
import GRDB

/// Names embedded in the background and searched by meaning, beside the text index.
/// Vectors are keyed by entry id and made from the name alone, so a move keeps its vector and a rename, or an id that now belongs to another name, is embedded again.
/// A pass embeds only what changed since the last one. `embedded_through` in the text index's `meta` is the highest id already queued into `embed_todo`,
/// and triggers queue any renamed, deleted or reused id at or below it, so a pass costs O(changed + new) and O(batch) memory; a new index or vector file costs one O(N).
actor SemanticIndex {
    /// Run on every open; the vector file's `epoch` decides whether what these record still describes it.
    static let tracking = """
        CREATE TABLE IF NOT EXISTS embed_todo (id INTEGER PRIMARY KEY);
        CREATE TRIGGER IF NOT EXISTS entry_embed_new AFTER INSERT ON entry
            WHEN new.id <= COALESCE((SELECT CAST(value AS INTEGER) FROM meta WHERE key = 'embedded_through'), 0)
            BEGIN INSERT OR IGNORE INTO embed_todo VALUES (new.id); END;
        CREATE TRIGGER IF NOT EXISTS entry_embed_renamed AFTER UPDATE OF name ON entry
            WHEN new.name <> old.name AND new.id <= COALESCE((SELECT CAST(value AS INTEGER) FROM meta WHERE key = 'embedded_through'), 0)
            BEGIN INSERT OR IGNORE INTO embed_todo VALUES (new.id); END;
        CREATE TRIGGER IF NOT EXISTS entry_embed_gone AFTER DELETE ON entry
            WHEN old.id <= COALESCE((SELECT CAST(value AS INTEGER) FROM meta WHERE key = 'embedded_through'), 0)
            BEGIN INSERT OR IGNORE INTO embed_todo VALUES (old.id); END;
        """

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
    /// Set by the app: a chat turn holds the model and the GPU, so embedding waits for it to end.
    private var turn: (isActive: @Sendable () -> Bool, waitForEnd: @Sendable () async -> Void)?

    init(embedder: any EntryEmbedder, store: VectorStore, maxVectors: Int, settle: Duration = .seconds(20), gate: IndexGate, pool: @escaping @Sendable () -> DatabasePool?, report: @escaping @Sendable (Int, Bool) -> Void) {
        self.embedder = embedder; self.store = store; self.maxVectors = maxVectors; self.settle = settle; self.gate = gate; self.pool = pool; self.report = report
    }

    nonisolated func nudge() { wake.continuation.yield() }

    func pauseDuringTurns(isActive: @escaping @Sendable () -> Bool, waitForEnd: @escaping @Sendable () async -> Void) {
        turn = (isActive, waitForEnd)
    }

    private func clear() async {
        while !Task.isCancelled {
            await gate.clear()
            guard let turn, turn.isActive() else { return }
            await turn.waitForEnd()
        }
    }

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

    /// Embeds the queued ids whose vector is missing or made from another name, lowest id first, in committed batches, so a stop loses at most one batch.
    /// An id leaves the queue only once its vector matches the name it has now; a rename that lands mid-batch stays queued for the next round.
    private func pass() async throws {
        guard let first = pool() else { return }
        let epoch = store.epoch
        try await first.write { db in
            guard try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'embedded_epoch'") != epoch else { return }
            try db.execute(sql: "DELETE FROM embed_todo")
            try db.execute(sql: "INSERT OR REPLACE INTO meta VALUES ('embedded_through', '0'), ('embedded_epoch', ?)", arguments: [epoch])
        }
        while !Task.isCancelled {
            await clear()
            guard let main = pool() else { return }
            let (ids, names) = try await main.write { db -> ([Int64], [Int64: String]) in
                let tail = try Int64.fetchAll(db, sql: """
                    SELECT id FROM entry WHERE id > (SELECT CAST(value AS INTEGER) FROM meta WHERE key = 'embedded_through') ORDER BY id LIMIT \(Self.passBatch)
                    """)
                if let top = tail.last {
                    try db.execute(sql: "INSERT OR IGNORE INTO embed_todo SELECT value FROM json_each(?)", arguments: [VectorStore.json(tail)])
                    try db.execute(sql: "UPDATE meta SET value = ? WHERE key = 'embedded_through'", arguments: [String(top)])
                }
                let ids = try Int64.fetchAll(db, sql: "SELECT id FROM embed_todo ORDER BY id LIMIT \(Self.passBatch)")
                let names = Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT id, name FROM entry WHERE id IN (SELECT value FROM json_each(?))", arguments: [VectorStore.json(ids)]).map { ($0["id"] as Int64, $0["name"] as String) })
                return (ids, names)
            }
            guard !ids.isEmpty else { break }
            let have = try store.names(of: ids)
            let orphans = have.keys.filter { names[$0] == nil }
            if !orphans.isEmpty { try store.delete(Array(orphans)) }
            let room = max(maxVectors - store.count, 0)
            let pending = ids.compactMap { id in names[id].flatMap { have[id] == $0 ? nil : (id, $0) } }
            try await embed(Array(pending.prefix(room)), replacing: pending.contains { have[$0.0] != nil })
            try await main.write { db in
                for id in ids { try db.execute(sql: "DELETE FROM embed_todo WHERE id = ?1 AND (SELECT name FROM entry WHERE id = ?1) IS ?2", arguments: [id, names[id]]) }
            }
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
            await clear()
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
