import Accelerate
import Foundation
import GRDB

/// One vector per entry id in a SQLite file of its own, so a bad vector file is dropped and refilled without touching the text index.
/// A row is `id`, the `name` it was made from, an int8 code per dimension and one float scale: `dimensions + 4` bytes of blob plus the name.
/// With 256 dimensions 400,000 rows are about 105 MB of vectors; the in-memory matrix is the same size and goes away when idle.
struct VectorStore: Sendable {
    let pool: DatabasePool
    let dimensions: Int

    /// Never throws for a bad file: it is deleted and made again, and nil only when even that fails (semantic search stays off).
    /// Vectors made under another signature are dropped, so an update to the model refills them.
    static func open(_ url: URL, signature: String, dimensions: Int) -> VectorStore? {
        func attempt() throws -> VectorStore {
            var configuration = Configuration()
            configuration.qos = .utility
            configuration.prepareDatabase { db in try db.execute(sql: "PRAGMA synchronous = NORMAL") }
            let pool = try DatabasePool(path: url.path, configuration: configuration)
            try pool.write { db in
                try db.execute(sql: """
                    CREATE TABLE IF NOT EXISTS entry_vec (id INTEGER PRIMARY KEY, name TEXT NOT NULL, scale REAL NOT NULL, vec BLOB NOT NULL);
                    CREATE INDEX IF NOT EXISTS entry_vec_name ON entry_vec (name);
                    CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
                    """)
                guard try String.fetchOne(db, sql: "PRAGMA quick_check(1)") == "ok" else { throw DatabaseError(message: "vector file is corrupt") }
                if try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'signature'") != signature {
                    try db.execute(sql: "DELETE FROM entry_vec")
                    try db.execute(sql: "INSERT OR REPLACE INTO meta VALUES ('signature', ?)", arguments: [signature])
                    try db.execute(sql: "INSERT OR REPLACE INTO meta VALUES ('epoch', ?)", arguments: [UUID().uuidString])
                }
            }
            return VectorStore(pool: pool, dimensions: dimensions)
        }
        if let store = try? attempt() { return store }
        removeFiles(url)
        return try? attempt()
    }

    static func removeFiles(_ url: URL) {
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
    }

    /// Symmetric int8: the largest component maps to 127, so a unit vector loses about 0.4% in cosine.
    static func quantize(_ vector: [Float]) -> (scale: Float, codes: [Int8]) {
        let peak = max(vector.map(abs).max() ?? 0, 1e-9)
        return (peak / 127, vector.map { Int8(($0 / peak * 127).rounded()) })
    }

    /// Names this set of vectors: it changes whenever the file is made again or emptied, which voids what the text index recorded about them.
    var epoch: String { (try? pool.read { try String.fetchOne($0, sql: "SELECT value FROM meta WHERE key = 'epoch'") }).flatMap { $0 } ?? "" }

    var count: Int { (try? pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM entry_vec") }).flatMap { $0 } ?? 0 }

    func put(_ rows: [(id: Int64, name: String, scale: Float, codes: [Int8])]) throws {
        try pool.write { db in
            for row in rows {
                try db.execute(sql: "INSERT OR REPLACE INTO entry_vec VALUES (?, ?, ?, ?)", arguments: [row.id, row.name, Double(row.scale), row.codes.withUnsafeBufferPointer { Data(buffer: $0) }])
            }
        }
    }

    /// Names stored for ids in `range`, O(r) for r rows in it.
    func names(in range: ClosedRange<Int64>) throws -> [Int64: String] {
        try pool.read { db in
            Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT id, name FROM entry_vec WHERE id BETWEEN ? AND ?", arguments: [range.lowerBound, range.upperBound]).map { ($0["id"] as Int64, $0["name"] as String) })
        }
    }

    func names(of ids: [Int64]) throws -> [Int64: String] {
        try pool.read { db in
            Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT id, name FROM entry_vec WHERE id IN (SELECT value FROM json_each(?))", arguments: [Self.json(ids)]).map { ($0["id"] as Int64, $0["name"] as String) })
        }
    }

    static func json(_ ids: [Int64]) -> String { "[" + ids.map(String.init).joined(separator: ",") + "]" }

    func delete(_ ids: [Int64]) throws {
        try pool.write { try $0.execute(sql: "DELETE FROM entry_vec WHERE id IN (SELECT value FROM json_each(?))", arguments: [Self.json(ids)]) }
    }

    /// The vector already made for this exact name, whatever entry it was made for.
    func stored(named name: String) throws -> (scale: Float, codes: [Int8])? {
        try pool.read { db in
            try Row.fetchOne(db, sql: "SELECT scale, vec FROM entry_vec WHERE name = ? LIMIT 1", arguments: [name]).flatMap { row in
                let data: Data = row["vec"]
                return data.count == dimensions ? (Float(row["scale"] as Double), data.withUnsafeBytes { Array($0.bindMemory(to: Int8.self)) }) : nil
            }
        }
    }

    func loadMatrix() throws -> VectorMatrix {
        var matrix = VectorMatrix(dimensions: dimensions)
        try pool.read { db in
            let cursor = try Row.fetchCursor(db, sql: "SELECT id, scale, vec FROM entry_vec")
            while let row = try cursor.next() {
                let data: Data = row["vec"]
                if data.count == dimensions { matrix.append(id: row["id"], scale: Float(row["scale"] as Double), bytes: data) }
            }
        }
        return matrix
    }
}

/// Every vector in memory, row major, for a brute force scan: O(N * d) per query, about 0.1 G multiply adds for 400,000 rows of 256.
struct VectorMatrix {
    let dimensions: Int
    private(set) var ids: [Int64] = []
    private var scales: [Float] = []
    private var codes: [Int8] = []

    init(dimensions: Int) { self.dimensions = dimensions }

    var count: Int { ids.count }

    mutating func append(id: Int64, scale: Float, codes row: [Int8]) {
        ids.append(id)
        scales.append(scale)
        codes.append(contentsOf: row)
    }

    mutating func append(id: Int64, scale: Float, bytes: Data) {
        ids.append(id)
        scales.append(scale)
        bytes.withUnsafeBytes { codes.append(contentsOf: $0.bindMemory(to: Int8.self)) }
    }

    /// Cosine of the unit vector `query` with every row, in row order. Blocks of rows are widened to float and multiplied with BLAS on all cores.
    func scores(for query: [Float]) -> [Float] {
        let n = count, d = dimensions
        guard n > 0, query.count == d else { return [] }
        let blockRows = 2048
        var out = [Float](repeating: 0, count: n)
        out.withUnsafeMutableBufferPointer { result in
            let target = result
            codes.withUnsafeBufferPointer { source in
                let blocks = (n + blockRows - 1) / blockRows
                DispatchQueue.concurrentPerform(iterations: blocks) { block in
                    let start = block * blockRows, rows = min(blockRows, n - start)
                    var wide = [Float](repeating: 0, count: rows * d)
                    vDSP_vflt8(source.baseAddress! + start * d, 1, &wide, 1, vDSP_Length(rows * d))
                    cblas_sgemv(CblasRowMajor, CblasNoTrans, Int32(rows), Int32(d), 1, wide, Int32(d), query, 1, 0, target.baseAddress! + start, 1)
                }
            }
        }
        vDSP.multiply(out, scales, result: &out)
        return out
    }
}
